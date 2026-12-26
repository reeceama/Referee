import AppKit
import SwiftUI

/// Scout: new papers for each project, found in the background while Referee is open.

private func query(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }

private func when(_ seconds: Double) -> String {
    let date = Date(timeIntervalSince1970: seconds)
    let format = DateFormatter()
    format.dateFormat = Calendar.current.isDateInToday(date) ? "'Today' HH:mm" : "d MMM HH:mm"
    return format.string(from: date)
}

// MARK: - Scout

private let weekdays = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

@MainActor
final class ScoutModel: ObservableObject {
    @Published var project = ""
    @Published var papers: [[String: Any]] = []
    @Published var checked: Double?
    @Published var next: Double?
    @Published var checking = false
    @Published var searchable = true
    @Published var email = ""
    /// This project's weekly email: on or off, its day (0 = Monday) and time.
    @Published var digestOn = false
    @Published var every = 7
    @Published var day = 0
    @Published var time = "09:00"

    /// "Mondays at 09:00", "Every day at 08:00", "Every 3 days at 09:00".
    var schedule: String {
        (every == 7 ? "\(weekdays[min(max(day, 0), 6)])s" : every == 1 ? "Every day" : "Every \(every) days") + " at \(time)"
    }
    @Published var problem: String?
    /// This project's Scout settings: its summary, papers a week, and which services it searches.
    @Published var summary = ""
    @Published var limit = 3
    @Published var openalex = true
    @Published var arxiv = true
    @Published var s2 = true
    @Published var web = false   // the web search costs more, so it's off until chosen
    /// Whether Scout runs for this project: paused, it searches and emails nothing.
    @Published var on = false
    /// When the web is next searched for this project's articles, code, datasets and talks (weekly).
    @Published var webNext: Double?

    var scope: String { project.isEmpty ? "all" : project }

    func load() async {
        project = (await API.get("settings"))?["project"] as? String ?? ""
        guard let found = await API.getPath("scout?project=\(query(scope))") else { return }
        papers = found["papers"] as? [[String: Any]] ?? []
        checked = found["checked"] as? Double
        next = found["next"] as? Double
        checking = found["checking"] as? Bool ?? false
        searchable = found["searchable"] as? Bool ?? true
        email = found["email"] as? String ?? ""
        let digest = found["digest"] as? [String: Any] ?? [:]
        digestOn = digest["on"] as? Bool ?? false
        every = digest["every"] as? Int ?? 7
        day = digest["day"] as? Int ?? 0
        time = digest["time"] as? String ?? "09:00"
        let settings = found["settings"] as? [String: Any] ?? [:]
        summary = settings["summary"] as? String ?? ""
        limit = settings["limit"] as? Int ?? 3
        openalex = settings["openalex"] as? Bool ?? true
        arxiv = settings["arxiv"] as? Bool ?? true
        s2 = settings["s2"] as? Bool ?? true
        web = settings["web"] as? Bool ?? false
        on = settings["on"] as? Bool ?? true
        webNext = found["web_next"] as? Double
    }

    func saveSettings(summary: String, limit: Int, openalex: Bool, arxiv: Bool, s2: Bool, web: Bool) {
        Task {
            _ = await API.post("scout/settings", ["project": project, "summary": summary, "limit": limit,
                                                  "openalex": openalex, "arxiv": arxiv, "s2": s2, "web": web])
            await load()
        }
    }

    func setRunning(_ running: Bool) {
        on = running
        Task { _ = await API.post("scout/settings", ["project": project, "on": running]); await load() }
    }

    func checkNow() {
        checking = true
        Task {
            _ = await API.post("scout/check", ["project": scope])
            try? await Task.sleep(for: .seconds(5))
            await load()
        }
    }

    func mark(_ paper: [String: Any], _ state: String, reason: String = "") {
        Task {
            let result = await API.post("scout/paper", ["id": paper["id"] as? String ?? "", "state": state, "reason": reason], timeout: 180)
            if let open = result?["open"] as? String, let url = URL(string: open) {
                // The site blocks Referee but not a browser: the browser extension saves it from there.
                NSWorkspace.shared.open(url)
                problem = nil
                for _ in 0..<12 {
                    try? await Task.sleep(for: .seconds(5))
                    await load()
                }
                return
            }
            problem = result?["ok"] as? Bool == true ? nil : (result?["reason"] as? String ?? "Couldn't add that paper.")
            await load()
        }
    }

    /// This project's weekly email: any of on or off, the address, the day and the time.
    func setDigest(on: Bool? = nil, address: String? = nil, every: Int? = nil, day: Int? = nil, time: String? = nil) {
        if let on { digestOn = on }
        var body: [String: Any] = ["project": project]
        if let every { body["every"] = every }
        if let on { body["on"] = on }
        if let address { body["email"] = address }
        if let day { body["day"] = day }
        if let time { body["time"] = time }
        Task { _ = await API.post("scout/email", body); await load() }
    }
}

struct ScoutView: View {
    @StateObject private var model = ScoutModel()
    @State private var settingEmail = false
    @State private var settingUp = false
    @State private var category = "new"
    @State private var selected: String?
    /// The find being dismissed from the list's right-click menu, asked for an optional reason.
    @State private var dismissing: String?
    /// Finds already opened, so new ones can be marked: kept on this Mac.
    @AppStorage("scoutOpened") private var opened = ""

    /// The tab's finds, section by section, newest first in each.
    private var shown: [[String: Any]] {
        let tab = model.papers.filter { ($0["state"] as? String == "added") == (category == "added") }
        return scoutKinds.flatMap { kind in tab.filter { kindOf($0) == kind.id } }
    }

    var body: some View {
        Group {
            if !model.searchable && model.papers.isEmpty {
                EmptyPage(symbol: "binoculars", title: "Nothing to search from yet",
                          message: "This project has no summary, no sources, and no notes or write-up with enough in them. Add a summary in Scout settings (⋯), or leave it: projects that don't use sources don't need Scout.")
            } else if model.papers.isEmpty {
                EmptyPage(symbol: "binoculars", title: model.checking ? "Looking" : "Nothing found yet",
                          message: model.checking ? "Searching journals, arXiv and the web for what would help this project, and keeping only what clearly would." :
                            "Scout looks for papers, articles, code, datasets and talks that would help this project. A week with nothing that clearly helps finds nothing.\(model.checked.map { " Last checked \(when($0))." } ?? "")",
                          action: model.checking ? nil : ("Check now", { model.checkNow() }))
            } else {
                GeometryReader { space in
                    HStack(spacing: 0) {
                        sidebar.frame(width: min(260, max(190, space.size.width * 0.34)))
                        Divider().opacity(0.4)
                        detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                await model.load()
                if selected == nil || !shown.contains(where: { $0["id"] as? String == selected }) { selected = shown.first?["id"] as? String }
                try? await Task.sleep(for: .seconds(model.checking ? 5 : 60))
            }
        }
        .onChange(of: category) { _, _ in selected = shown.first?["id"] as? String }
        .onChange(of: selected) { _, id in
            if let id, !opened.split(separator: " ").contains(Substring(id)) {
                opened = (opened.split(separator: " ").suffix(400).map(String.init) + [id]).joined(separator: " ")
            }
        }
        .sheet(isPresented: $settingEmail) { ScoutEmail(model: model) }
        .sheet(isPresented: $settingUp) { ScoutSettings(model: model) }
        .pageActions {
            HStack(spacing: 14) {
            if !model.project.isEmpty { ScoutDismissedButton(project: model.project) { Task { await model.load() } } }
            Menu {
                Button("Check now") { model.checkNow() }
                if !model.project.isEmpty {
                    Button("Scout settings") { settingUp = true }
                    Button(model.on ? "Pause Scout for this project" : "Resume Scout") { model.setRunning(!model.on) }
                    Divider()
                    Button {
                        // The first time, it asks for the address; after that it just switches.
                        if model.digestOn { model.setDigest(on: false) }
                        else if model.email.isEmpty { settingEmail = true }
                        else { model.setDigest(on: true) }
                    } label: {
                        if model.digestOn { Label("Email digest", systemImage: "checkmark") } else { Text("Email digest") }
                    }
                    if model.digestOn {
                        Text("\(model.schedule) to \(model.email)")
                        Button("Change schedule or address") { settingEmail = true }
                    }
                }
            } label: { HeaderIcon("ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .id("\(model.digestOn)-\(model.every)-\(model.day)-\(model.time)-\(model.project)-\(model.on)")
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("", selection: $category) {
                Text("New (\(model.papers.filter { $0["state"] as? String != "added" }.count))").tag("new")
                Text("Added").tag("added")
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(.horizontal, 10).padding(.top, 12)
            Text(model.checking ? "Checking" : !model.on && !model.project.isEmpty ? "Paused · nothing is searched or emailed" :
                    [model.checked.map { "Checked \(when($0).lowercased())" },
                     model.web && !model.project.isEmpty ? model.webNext.map { $0 <= Date().timeIntervalSince1970 ? "web at the next check" : "web next on \(day($0))" } : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                .font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                .padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 4)
            if let problem = model.problem {
                Text(problem).font(Scaled.style(11, .regular)).foregroundStyle(.orange).padding(.horizontal, 18).padding(.bottom, 4)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if shown.isEmpty {
                        Text(category == "added" ? "What you add to the Library appears here." : "Nothing new.")
                            .font(Scaled.style(11, .regular)).foregroundStyle(.tertiary)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    let seen = Set(opened.split(separator: " ").map(String.init))
                    ForEach(shown.indices, id: \.self) { i in
                        let paper = shown[i]
                        let id = paper["id"] as? String ?? ""
                        // Each section's heading, above its first find.
                        if i == 0 || kindOf(shown[i - 1]) != kindOf(paper) {
                            Text(scoutKinds.first { $0.id == kindOf(paper) }?.section ?? "")
                                .font(Scaled.style(11, .regular)).foregroundStyle(.tertiary)
                                .padding(.horizontal, 10).padding(.top, i == 0 ? 4 : 14).padding(.bottom, 2)
                        }
                        HStack(alignment: .top, spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(paper["title"] as? String ?? "").font(Fonts.heading(14, .semibold)).lineLimit(3)
                                Text([model.project.isEmpty ? paper["project"] as? String : nil, venue(paper), date(paper)].compactMap { $0 }.joined(separator: " · "))
                                    .font(Scaled.style(10, .regular)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if category == "new" && !seen.contains(id) {
                                Circle().fill(Color.accentColor).frame(width: 7, height: 7).padding(.top, 5)
                                    .help("Not opened yet")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(selected == id ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                        .onTapGesture { selected = id }
                        .contextMenu {
                            if paper["state"] as? String != "added" {
                                Button("Add to Library") { model.mark(paper, "added") }
                                Button("Dismiss") { dismissing = id }
                            }
                        }
                        .popover(isPresented: Binding(get: { dismissing == id }, set: { if !$0 { dismissing = nil } }), arrowEdge: .trailing) {
                            DismissReason { reason in dismissing = nil; model.mark(paper, "dismissed", reason: reason) } cancel: { dismissing = nil }
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let paper = shown.first(where: { $0["id"] as? String == selected }) {
            PaperDetail(paper: paper, add: { model.mark(paper, "added") }, dismiss: { model.mark(paper, "dismissed", reason: $0) })
                .id(selected)
        } else {
            EmptyPage(symbol: "binoculars", title: shown.isEmpty ? "Nothing here" : "Choose a paper")
        }
    }

    private func day(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(.dateTime.day().month(.abbreviated))
    }
}

/// Scout's sections, in order: [id, section heading, one of them].
let scoutKinds: [(id: String, section: String, one: String)] = [
    ("paper", "Academic papers", "Academic paper"), ("article", "Articles", "Article"), ("code", "Code", "Code"),
    ("dataset", "Datasets", "Dataset"), ("talk", "Talks and notes", "Talk or notes")]

private func kindOf(_ paper: [String: Any]) -> String { paper["kind"] as? String ?? "paper" }

private func venue(_ paper: [String: Any]) -> String? {
    (paper["venue"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (kindOf(paper) == "paper" ? "arXiv" : nil)
}

/// When it was published: the day when known, the year alone when that's all there is, nothing when unknown.
private func date(_ paper: [String: Any]) -> String? {
    guard let seconds = paper["published"] as? Double, seconds > 0 else { return nil }
    let day = Date(timeIntervalSince1970: seconds)
    let utc = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: day)
    return utc.month == 1 && utc.day == 1 && kindOf(paper) != "paper" ? String(utc.year ?? 0) : day.formatted(.dateTime.day().month(.abbreviated).year())
}

/// Scout's dismissed finds, from the trash icon in its header: each one's reason, to give or change, and
/// Put back to see it under New again. They're kept, since they're what stops Scout finding the same again.
private struct ScoutDismissedButton: View {
    let project: String
    let changed: () -> Void
    @State private var open = false
    @State private var items: [[String: Any]] = []

    var body: some View {
        Button { open = true } label: { HeaderIcon("trash") }
            .buttonStyle(.borderless)
            .help("Dismissed")
            .accessibilityLabel("Dismissed")
            .foregroundStyle(.secondary)
            .popover(isPresented: $open, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Dismissed").font(Scaled.style(13, .semibold)).padding(.bottom, 4)
                    Text("Kept so Scout leaves out finds like them. Put one back to see it under New again.")
                        .font(Scaled.style(10, .regular)).foregroundStyle(.secondary).padding(.bottom, 10)
                        .fixedSize(horizontal: false, vertical: true)
                    if items.isEmpty {
                        Text("Nothing dismissed.").foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                DismissedRow(item: item) { putBack(item) }
                                Hairline()
                            }
                        }
                    }
                    .frame(height: min(CGFloat(max(items.count, 1)) * 92, 440))
                }
                .padding(16)
                .frame(width: 440)
                .task { await load() }
            }
    }

    private func load() async {
        let p = project.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        items = await API.getList("scout/dismissed?project=\(p)")
    }

    private func putBack(_ item: [String: Any]) {
        Task {
            _ = await API.post("scout/paper", ["id": item["id"] as? String ?? "", "state": "new"])
            await load()
            changed()
        }
    }
}

private struct DismissedRow: View {
    let item: [String: Any]
    let putBack: () -> Void
    @State private var reason = ""
    @FocusState private var editing: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item["title"] as? String ?? "").lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if let at = item["dismissed"] as? Double {
                    Text("Dismissed " + Date(timeIntervalSince1970: at).formatted(.relative(presentation: .named)))
                        .font(Scaled.style(10, .regular)).foregroundStyle(.secondary)
                }
                TextField("Reason", text: $reason)
                    .textFieldStyle(.roundedBorder)
                    .font(Scaled.style(12, .regular))
                    .focused($editing)
                    .onSubmit { store() }
                    .onChange(of: editing) { _, now in if !now { store() } }
                    .onDisappear { store() }
            }
            Spacer(minLength: 0)
            Button("Put back", action: putBack).buttonStyle(.borderless)
        }
        .padding(.vertical, 8)
        .onAppear { reason = item["reason"] as? String ?? "" }
    }

    private func store() {
        guard reason != (item["reason"] as? String ?? "") else { return }
        Task { _ = await API.post("scout/reason", ["id": item["id"] as? String ?? "", "reason": reason]) }
    }
}

/// Asked before a find is dismissed: why, optionally, so Scout leaves out finds like it later.
private struct DismissReason: View {
    let done: (String) -> Void
    let cancel: () -> Void
    @State private var reason = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Dismiss this find?").font(Scaled.style(13, .medium))
            Text("A reason helps Scout leave out finds like it. It's optional.")
                .font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Reason", text: $reason)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { done(reason) }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Dismiss") { done(reason) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 280)
        .onAppear { focused = true }
    }
}

private struct PaperDetail: View {
    let paper: [String: Any]
    let add: () -> Void
    let dismiss: (String) -> Void
    @State private var adding = false
    @State private var asking = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(scoutKinds.first { $0.id == kindOf(paper) }?.one ?? "Academic paper")
                        .font(Scaled.style(11, .regular)).foregroundStyle(.tertiary)
                    Text(paper["title"] as? String ?? "").font(Fonts.heading(19, .semibold)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    let authors = paper["authors"] as? [String] ?? []
                    Text(([authors.isEmpty ? nil : authors.joined(separator: ", ") + (authors.count >= 4 ? " and others" : ""), venue(paper), date(paper)] as [String?])
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(Scaled.style(12, .regular)).foregroundStyle(.secondary)
                }
                if let why = paper["why"] as? String, !why.isEmpty {
                    PageSection("Why it's relevant") {
                        Text(why).font(Scaled.style(13, .regular)).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if kindOf(paper) == "paper" {
                    PageSection("Close to") {
                        Text((paper["near"] as? String).map { $0 == "your summary" ? "Your summary" : $0 } ?? "Your reading").font(Scaled.style(13, .regular))
                    }
                }
                if let abstract = paper["abstract"] as? String, !abstract.isEmpty {
                    PageSection("Abstract") {
                        Text(abstract).font(Scaled.style(13, .regular)).foregroundStyle(.secondary)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 10) {
                    if paper["state"] as? String == "added" {
                        Label("In Library", systemImage: "checkmark").font(Scaled.style(12, .regular)).foregroundStyle(.secondary)
                    } else if adding {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Add to Library") { adding = true; add() }.glassButton()
                    }
                    if let url = URL(string: paper["url"] as? String ?? "") {
                        Link(kindOf(paper) == "paper" ? "Open the paper" : "Open", destination: url).font(Scaled.style(12, .regular))
                    }
                    if paper["state"] as? String != "added" {
                        Button("Dismiss") { asking = true }.buttonStyle(.borderless).foregroundStyle(.secondary)
                            .popover(isPresented: $asking, arrowEdge: .bottom) {
                                DismissReason { reason in asking = false; dismiss(reason) } cancel: { asking = false }
                            }
                    }
                }
            }
            .padding(22)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ScoutEmail: View {
    @ObservedObject var model: ScoutModel
    @Environment(\.dismiss) private var close
    @State private var address = ""
    @State private var day = 0
    @State private var time = Date()
    /// "daily", "weekly" or "days", with how many days for the last.
    @State private var often = "weekly"
    @State private var days = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Email digest").font(Scaled.style(15, .medium))
            Text("This project's new papers are emailed on the schedule below, alongside showing in Scout. Mail on this Mac sends them from its default account, while Referee is open. When there are no new papers, nothing is sent.")
                .font(Scaled.style(12, .regular)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Email address", text: $address).textFieldStyle(.roundedBorder)
            VStack(alignment: .leading, spacing: 4) {
                Text("How often").font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                Picker("How often", selection: $often) {
                    Text("Daily").tag("daily")
                    Text("Weekly").tag("weekly")
                    Text("Every few days").tag("days")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            HStack {
                if often == "weekly" {
                    Picker("Day", selection: $day) {
                        ForEach(0..<7, id: \.self) { Text(weekdays[$0]).tag($0) }
                    }
                    .fixedSize()
                } else if often == "days" {
                    Stepper("Every \(days) days", value: $days, in: 2...30).fixedSize()
                }
                DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                    .fixedSize()
            }
            Text("The address is the same for every project.").font(Scaled.style(11, .regular)).foregroundStyle(.tertiary)
            HStack {
                Spacer()
                Button("Cancel") { close() }
                Button(model.digestOn ? "Save" : "Turn on") {
                    model.setDigest(on: true, address: address, every: often == "daily" ? 1 : often == "weekly" ? 7 : days, day: day,
                                    time: time.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)))
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!address.contains("@"))
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            address = model.email
            day = model.day
            often = model.every == 1 ? "daily" : model.every == 7 ? "weekly" : "days"
            if model.every != 1 && model.every != 7 { days = model.every }
            let parts = model.time.split(separator: ":").compactMap { Int($0) }
            time = Calendar.current.date(bySettingHour: parts.first ?? 9, minute: parts.last ?? 0, second: 0, of: Date()) ?? Date()
        }
    }
}

private struct ScoutSettings: View {
    @ObservedObject var model: ScoutModel
    @Environment(\.dismiss) private var close
    @State private var summary = ""
    @State private var limit = 3
    @State private var openalex = true
    @State private var arxiv = true
    @State private var s2 = true
    @State private var web = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Scout for \(model.project)").font(Scaled.style(15, .medium))
            VStack(alignment: .leading, spacing: 4) {
                Text("What this project is about").font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                TextEditor(text: $summary)
                    .font(Scaled.style(13, .regular))
                    .frame(height: 80)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.15)))
                Text("In your own words. Scout searches from it, and only keeps what addresses it.")
                    .font(Scaled.style(11, .regular)).foregroundStyle(.tertiary)
            }
            Stepper("At most \(limit) a week in each section", value: $limit, in: 1...3)
            VStack(alignment: .leading, spacing: 4) {
                Text("Searches").font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                Toggle("OpenAlex (journals and preprints)", isOn: $openalex)
                Toggle("arXiv", isOn: $arxiv)
                Toggle("Semantic Scholar: more like your Library", isOn: $s2)
                Toggle("The web, weekly: articles, code, datasets, and talks and notes", isOn: $web)
            }
            .toggleStyle(.checkbox)
            HStack {
                Spacer()
                Button("Cancel") { close() }
                Button("Save") {
                    model.saveSettings(summary: summary, limit: limit, openalex: openalex, arxiv: arxiv, s2: s2, web: web)
                    close()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            summary = model.summary; limit = model.limit
            openalex = model.openalex; arxiv = model.arxiv; s2 = model.s2; web = model.web
        }
    }
}
