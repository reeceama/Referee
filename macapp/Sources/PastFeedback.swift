import SwiftUI

/// Feedback received on past work, by project: each piece with its points, what was said and what you
/// changed, and the points that keep coming up across your work (found on this Mac, without AI). The
/// reflection counts it and its check reads it.
struct PastFeedbackItem: Codable, Identifiable, Equatable {

    struct Point: Codable, Identifiable, Equatable {
        var id = UUID().uuidString
        var text = ""
        var changed = ""
    }

    var id = UUID().uuidString
    var project = ""
    var title = ""
    var date = Meeting.today
    var source = ""          // who gave it
    var points: [Point] = []
    var created: Double?

    var day: String { Meeting(date: date).day }
}


@MainActor
final class PastFeedbackModel: ObservableObject {

    @Published var items: [PastFeedbackItem] = []
    @Published var projects: [String] = []
    @Published var filter = "all"
    @Published var selected: String? = UserDefaults.standard.string(forKey: "lastFeedback") {
        didSet { if let selected { UserDefaults.standard.set(selected, forKey: "lastFeedback") } }
    }
    @Published var recurring: [[String: Any]] = []
    private var current = ""
    private var pending: Task<Void, Never>?

    private var query: String { filter.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "all" }

    func load(filter: String) {
        self.filter = filter
        Task {
            if let settings = await API.get("settings") {
                projects = settings["projects"] as? [String] ?? []
                current = settings["project"] as? String ?? ""
                if self.filter == "all" && !current.isEmpty { self.filter = current }  // follow the main window's project
            }
            await reload()
        }
    }

    func reload() async {
        guard let data = await API.request("past-feedback?project=\(query)"),
              let found = try? JSONDecoder().decode([PastFeedbackItem].self, from: data) else { return }
        items = found
        if selected == nil || !items.contains(where: { $0.id == selected }) { selected = items.first?.id }
        recurring = await API.getList("past-feedback/recurring")
    }

    func add() {
        var item = PastFeedbackItem()
        item.created = Date().timeIntervalSince1970
        item.project = filter == "all" ? current : filter == "none" ? "" : filter
        item.points = [.init()]
        items.insert(item, at: 0)
        selected = item.id
        save(item, now: true)
    }

    func save(_ item: PastFeedbackItem, now: Bool = false) {
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        items.sort { $0.date != $1.date ? $0.date > $1.date : ($0.created ?? 0) > ($1.created ?? 0) }
        pending?.cancel()
        pending = Task {
            if !now { try? await Task.sleep(nanoseconds: 700_000_000) }
            guard !Task.isCancelled, let body = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any] else { return }
            _ = await API.post("past-feedback", body)
            recurring = await API.getList("past-feedback/recurring")
        }
    }

    func delete(_ id: String) {
        items.removeAll { $0.id == id }
        selected = items.first?.id
        Task {
            _ = await API.delete("past-feedback?id=\(id)")
            NotificationCenter.default.post(name: .refereeDeleted, object: nil)   // offers Undo
            recurring = await API.getList("past-feedback/recurring")
        }
    }
}


/// The feedback list beside the piece open, as in AI Use; "Keeps coming up" shows the recurring points.
struct PastFeedbackView: View {

    @ObservedObject var model: PastFeedbackModel
    @State private var armed = false
    @State private var showRecurring = false
    @State private var deleting: String?

    var body: some View {
        GeometryReader { space in
            HStack(spacing: 0) {
                sidebar.frame(width: min(240, max(180, space.size.width * 0.32)))
                Divider().opacity(0.4)
                if showRecurring {
                    recurringPage
                } else if let item = model.items.first(where: { $0.id == model.selected }) {
                    PastFeedbackEditor(model: model, item: item, armed: $armed).id(item.id)
                } else {
                    EmptyPage(symbol: "text.bubble", title: "No feedback yet",
                              message: "Add the feedback you get on your work, and what you changed because of it. Your reflection draws on it, and points that keep coming up are gathered.",
                              action: ("Add Feedback", { model.add() }))
                }
            }
        }
        .onChange(of: model.selected) { _, _ in showRecurring = false }
        .confirmationDialog("Delete this feedback?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) { if let id = deleting { model.delete(id) }; deleting = nil }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text("It stays in Recently Deleted for 30 days.")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Project", selection: Binding(get: { model.filter }, set: { value in
                model.filter = value
                Task { await model.reload() }
            })) {
                Text("All Projects").tag("all")
                ForEach(model.projects, id: \.self) { Text($0).tag($0) }
                Text("No Project").tag("none")
            }
            .labelsHidden()
            .padding(.top, 12)
            Button { showRecurring = true } label: {
                Label("Keeps Coming Up", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity, alignment: .leading)
            }
            .glassButton()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.items) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title.isEmpty ? "Feedback" : item.title).font(Fonts.heading(15, .semibold)).lineLimit(2)
                            Text([item.day, item.source].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(Scaled.style(10, .regular))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(model.selected == item.id && !showRecurring ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                        .onTapGesture { model.selected = item.id; showRecurring = false }
                        .contextMenu {
                            Button("Delete", role: .destructive) { deleting = item.id }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
    }

    /// Points made in more than one piece of feedback, across all your work.
    private var recurringPage: some View {
        Page {
            Text("Keeps coming up").font(Fonts.heading(28, .regular))
            Text("Points made in more than one piece of feedback, across all your projects.")
                .font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                .padding(.top, 2)
            Hairline().padding(.vertical, 22)
            if model.recurring.isEmpty {
                Text("Nothing yet. Points show here once two pieces of feedback make the same one.").foregroundStyle(.secondary)
            }
            ForEach(Array(model.recurring.enumerated()), id: \.offset) { _, group in
                VStack(alignment: .leading, spacing: 3) {
                    Text(group["point"] as? String ?? "")
                    Text("\(group["times"] as? Int ?? 0) times · " + (group["titles"] as? [String] ?? []).joined(separator: ", "))
                        .font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
                Hairline()
            }
        }
    }
}


struct PastFeedbackEditor: View {

    @ObservedObject var model: PastFeedbackModel
    @State var item: PastFeedbackItem
    @Binding var armed: Bool

    private var date: Binding<Date> {
        Binding(get: {
            let format = DateFormatter()
            format.dateFormat = "yyyy-MM-dd"
            return format.date(from: item.date) ?? Date()
        }, set: { value in
            let format = DateFormatter()
            format.dateFormat = "yyyy-MM-dd"
            item.date = format.string(from: value)
        })
    }

    var body: some View {
        Page {
            PageTitle(placeholder: "Title", text: $item.title)
            DetailsRow {
                DateDetail(date: date)
                DetailDivider()
                ProjectDetail(project: $item.project, projects: model.projects)
                DetailDivider()
                TextDetail(symbol: "person", placeholder: "From", text: $item.source)
            }
            .padding(.top, 10)
            Hairline().padding(.vertical, 22)
            VStack(alignment: .leading, spacing: 22) {
                ForEach($item.points) { $point in
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .firstTextBaseline) {
                            PageSection("What they said") { MarkdownField(placeholder: "The point", text: $point.text) }
                            Button { item.points.removeAll { $0.id == point.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .help("Remove this point")
                        }
                        PageSection("What you changed") { MarkdownField(placeholder: "What you changed", text: $point.changed) }
                    }
                    Hairline()
                }
                Button { item.points.append(.init()) } label: { Label("Add Point", systemImage: "plus") }
                    .buttonStyle(.borderless)
            }
            HStack {
                Spacer()
                DeleteLink(title: "Delete feedback", armed: $armed) { model.delete(item.id) }
            }
            .padding(.top, 32)
        }
        .onChange(of: item) { _, changed in model.save(changed) }
    }
}
