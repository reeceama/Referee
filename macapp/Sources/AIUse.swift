import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A running record of AI use, by project, and the declaration drafted from it. The draft is
/// assembled from the entries by the server with a fixed template, not written by AI.
struct AIUse: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var project = ""
    var date = Meeting.today
    var tool = ""
    var version = ""
    var purpose = ""
    var prompt = ""
    var response = ""
    var checked = ""
    var created: Double?
    var order: Double?       // set when moved within its day; higher is nearer the top

    var rank: Double { order ?? created ?? 0 }

    /// What it says, as the server keeps it (trimmed): a space just typed at the end isn't a change.
    var content: [String] {
        [project, date, tool, version, purpose, prompt, response, checked].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    var day: String { Meeting(date: date).day }

    /// Nothing written yet: a draft, which always shows today's date.
    var isBlank: Bool {
        [tool, version, purpose, prompt, response, checked].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}


@MainActor
final class AIUseModel: ObservableObject {

    @Published var entries: [AIUse] = []
    @Published var projects: [String] = []
    @Published var filter = "all"
    // Remembered, so Referee reopens on the entry you had open.
    @Published var selected: String? = UserDefaults.standard.string(forKey: "lastAIUse") {
        didSet { if let selected { UserDefaults.standard.set(selected, forKey: "lastAIUse") } }
    }
    @Published var declaration = ""
    @Published var preset = "custom"         // this project's template: "paragraph" or "custom" (its own wording)
    @Published var used = ""                 // its wording when AI was used, with {tools} and so on
    @Published var unused = ""               // and when it wasn't
    private var current = ""
    private var pending: [String: Task<Void, Never>] = [:]   // by entry, so editing one doesn't cancel another's save
    private var unsaved = Set<String>()
    private var touched = Date.distantPast   // when something was last changed here
    @Published var updates = 0               // the open entry changed elsewhere: its editor is reloaded

    /// Entries added, edited or deleted elsewhere (by Claude, say), while this page is open. Leaves alone
    /// anything being changed here.
    @discardableResult
    func refresh() async -> Bool {
        guard unsaved.isEmpty, touched.timeIntervalSinceNow < -3 else { return false }
        let (asked, before) = (filter, touched)
        guard let data = await API.request("ai-log?project=\(query)"),
              let found = try? JSONDecoder().decode([AIUse].self, from: data),
              asked == filter, before == touched else { return false }
        let open = entries.first { $0.id == selected }
        let merged = found.map { new in
            entries.first { $0.id == new.id && $0.content == new.content && $0.rank == new.rank } ?? new
        }
        guard merged != entries else { return true }
        entries = merged
        if !entries.contains(where: { $0.id == selected }) { selected = entries.first?.id }
        else if let open, let now = entries.first(where: { $0.id == open.id }), now.content != open.content { updates += 1 }
        await draft()
        return true
    }

    /// Asked for with the button: what's been changed here is saved first. False if that or the log couldn't be reached.
    func refreshNow() async -> Bool {
        for save in pending.values { await save.value }
        guard unsaved.isEmpty else { return false }
        touched = .distantPast
        return await refresh()
    }

    private var query: String { filter.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "all" }

    func load() {
        Task {
            if let settings = await API.get("settings") {
                projects = settings["projects"] as? [String] ?? []
                current = settings["project"] as? String ?? ""
                if filter == "all" && !current.isEmpty { filter = current }  // follow the main window's project
            }
            await reload()
        }
    }

    func reload() async {
        guard let data = await API.request("ai-log?project=\(query)"),
              let found = try? JSONDecoder().decode([AIUse].self, from: data) else { return }
        entries = found
        // Blank drafts left from an earlier day move to today, as in Meetings.
        for (index, entry) in entries.enumerated() where entry.isBlank && entry.date != Meeting.today {
            entries[index].date = Meeting.today
            if let body = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(entries[index])) as? [String: Any] {
                _ = await API.post("ai-log", body)
            }
        }
        if selected == nil || !entries.contains(where: { $0.id == selected }) { selected = entries.first?.id }
        await draft()
    }

    func draft() async {
        let found = await API.getPath("ai-log/declaration?project=\(query)") ?? [:]
        declaration = found["text"] as? String ?? ""
        preset = found["preset"] as? String ?? "custom"
        used = found["used"] as? String ?? ""
        unused = found["unused"] as? String ?? ""
    }

    /// Sets this project's template: a preset as it is, or custom wording.
    func setTemplate(_ preset: String, used: String = "", unused: String = "") {
        Task {
            _ = await API.post("ai-log/template", ["project": filter, "preset": preset, "used": used, "unused": unused])
            await draft()
        }
    }

    func add() {
        touched = Date()
        var entry = AIUse()
        entry.created = Date().timeIntervalSince1970   // newest of its day, so it's at the end the list adds to
        entry.project = filter == "all" ? current : filter == "none" ? "" : filter
        entries.insert(entry, at: 0)
        selected = entry.id
        save(entry, now: true)
    }

    /// Newest day first, then the order within a day, as the server sorts them.
    private func sort() {
        entries.sort { $0.date != $1.date ? $0.date > $1.date : $0.rank > $1.rank }
    }

    /// The entry next to this one on the same day, above (-1) or below (1), if there is one.
    func neighbour(of entry: AIUse, _ step: Int) -> AIUse? {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }),
              entries.indices.contains(index + step), entries[index + step].date == entry.date else { return nil }
        return entries[index + step]
    }

    /// Swaps an entry with its neighbour on the same day.
    func move(_ entry: AIUse, _ step: Int) {
        touched = Date()
        guard var other = neighbour(of: entry, step) else { return }
        var moved = entry
        (moved.order, other.order) = (other.rank, entry.rank)
        if moved.order == other.order { moved.order = other.rank - Double(step) }
        for changed in [moved, other] {
            if let index = entries.firstIndex(where: { $0.id == changed.id }) { entries[index] = changed }
            if let body = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(changed)) as? [String: Any] {
                Task { _ = await API.post("ai-log", body) }
            }
        }
        sort()
    }

    /// Drops one entry just above another on the same day.
    /// Drops one entry onto another on the same day: dragged down, it goes below it; dragged up, above.
    /// `flipped` when the list is shown oldest first.
    func place(_ id: String, onto target: AIUse, flipped: Bool = false) {
        touched = Date()
        let shown = flipped ? Array(entries.reversed()) : entries
        guard id != target.id, var moved = entries.first(where: { $0.id == id }), moved.date == target.date,
              let from = shown.firstIndex(where: { $0.id == id }), let to = shown.firstIndex(where: { $0.id == target.id }) else { return }
        let others = shown.filter { $0.id != id }
        guard let at = others.firstIndex(where: { $0.id == target.id }) else { return }
        let side = from < to ? 1 : -1                   // after the target on screen, or before it
        let beside = others.indices.contains(at + side) && others[at + side].date == target.date ? others[at + side] : nil
        // On screen, ranks fall going down (newest first) or rise (oldest first).
        let down: Double = flipped ? 1 : -1
        moved.order = beside.map { ($0.rank + target.rank) / 2 } ?? target.rank + Double(side) * down
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index] = moved }
        if let body = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(moved)) as? [String: Any] {
            Task { _ = await API.post("ai-log", body) }
        }
        sort()
    }

    func save(_ entry: AIUse, now: Bool = false) {
        touched = Date()
        if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index] = entry; sort() }
        pending[entry.id]?.cancel()
        unsaved.insert(entry.id)
        pending[entry.id] = Task {
            if !now { try? await Task.sleep(nanoseconds: 700_000_000) }
            guard !Task.isCancelled, let body = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any] else { return }
            let saved = await API.post("ai-log", body) != nil
            guard !Task.isCancelled else { return }   // changed again meanwhile: that save follows
            if saved { unsaved.remove(entry.id) }     // not saved: kept here rather than replaced
            await draft()
        }
    }

    func delete(_ id: String) {
        touched = Date()
        pending[id]?.cancel()   // or a save still waiting would bring it back
        unsaved.remove(id)
        entries.removeAll { $0.id == id }
        selected = entries.first?.id
        Task {
            _ = await API.delete("ai-log?id=\(id)")
            NotificationCenter.default.post(name: .refereeDeleted, object: nil)   // offers Undo
            await draft()
        }
    }

    func export(_ format: String) async -> String? {
        guard let data = await API.request("ai-log/export?project=\(query)&format=\(format)", timeout: 10) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

struct AIUseView: View {

    @StateObject private var model = AIUseModel()
    @State private var armed = false
    @State private var copied = ""
    @State private var showDeclaration = false
    @State private var showReflection = false
    @State private var renaming: AIUse?
    @State private var newName = ""
    @State private var renames = 0
    @State private var deleting: String?   // the entry waiting for "are you sure"
    @AppStorage("aiUseOldestFirst") private var oldestFirst = false
    @State private var importing: String?   // the Claude or ChatGPT export being imported from
    @State private var notExport = false

    var body: some View {
        // The list: about a third of the page, 180 to 240 points, so the entry always has most of it.
        GeometryReader { space in
        HStack(spacing: 0) {
            sidebar.frame(width: min(240, max(180, space.size.width * 0.32)))
            Divider().opacity(0.4)
            if showDeclaration {
                declaration
            } else if showReflection {
                ReflectionView(project: model.filter, entries: model.entries).id(model.filter)
            } else if let entry = model.entries.first(where: { $0.id == model.selected }) {
                AIUseEditor(model: model, entry: entry, armed: $armed).id("\(entry.id)-\(renames)-\(model.updates)")  // reloaded after a rename, or a change made elsewhere
            } else {
                EmptyPage(symbol: "sparkles", title: "No AI use logged",
                          message: "Note each use of an AI tool as it happens: what you used it for, and how you checked what it gave you. Your disclosure is drafted from these.",
                          action: ("Log AI Use", { model.add() }))
            }
        }
        }
        .onAppear { model.load() }
        .onChange(of: model.filter) { _, _ in Task { await model.reload() } }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled { await model.refresh() }
            }
        }
        .pageActions { HStack(spacing: 14) { importButton; RecentlyDeletedButton(kind: "ai-use", project: model.filter, inHeader: true) { Task { await model.reload() } }; addButton } }
        .sheet(item: Binding(get: { importing.map { ChatExport(path: $0) } }, set: { importing = $0?.path })) { export in
            ChatImportSheet(path: export.path, project: model.filter == "all" ? "" : model.filter, projects: model.projects) { ids in
                Task {
                    await model.reload()
                    if let first = ids.first { model.selected = first; showDeclaration = false; showReflection = false }
                }
            }
        }
        .alert("That isn't a Claude or ChatGPT export", isPresented: $notExport) {
            Button("OK") {}
        } message: {
            Text("Choose the .zip file Claude or ChatGPT emailed you, or the conversations.json inside it.")
        }
        .confirmationDialog("Delete this entry?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) { if let id = deleting { model.delete(id) }; deleting = nil }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text("It stays in Recently Deleted for 30 days.")
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("What you used it for", text: $newName)
            Button("Rename") {
                if var entry = renaming { entry.purpose = newName; model.save(entry, now: true); renames += 1 }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private var up: Int { oldestFirst ? 1 : -1 }   // a step up the list as shown

    /// Reads the export file Claude or ChatGPT lets you download, so chats needn't be logged by hand.
    private var importButton: some View {
        Button {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.zip, .json]
            panel.prompt = "Import"
            panel.message = "Choose your Claude or ChatGPT data export: the .zip file, or the conversations.json inside it."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            importing = url.path
        } label: { HeaderIcon("square.and.arrow.down") }
            .buttonStyle(.borderless)
            .help("Import from Claude or ChatGPT")
    }

    private var addButton: some View {
        Button { showDeclaration = false; showReflection = false; model.add() } label: { HeaderIcon("plus") }
            .buttonStyle(.borderless)
            .help("Log AI use")
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Project", selection: $model.filter) {
                Text("All Projects").tag("all")
                ForEach(model.projects, id: \.self) { Text($0).tag($0) }
                Text("No Project").tag("none")
            }
            .labelsHidden()
            .padding(.top, 12)
            OrderPicker(oldestFirst: $oldestFirst)
            Button { showReflection = false; showDeclaration = true; Task { await model.draft() } } label: {
                Label("Disclosure", systemImage: "checkmark.seal").frame(maxWidth: .infinity, alignment: .leading)
            }
            .glassButton()
            Button { showDeclaration = false; showReflection = true } label: {
                Label("Reflection", systemImage: "pencil.line").frame(maxWidth: .infinity, alignment: .leading)
            }
            .glassButton()
            // Rows drawn by Referee, full width and in line with the buttons above, at any width.
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(oldestFirst ? model.entries.reversed() : model.entries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.purpose.isEmpty ? "AI use" : entry.purpose).font(Fonts.heading(15, .semibold)).lineLimit(2)
                            Text([entry.day, entry.tool].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(Scaled.style(10, .regular))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        // A soft grey pill for the open one, as in the main sidebar (not the system's bright blue).
                        .background(model.selected == entry.id ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                        .onTapGesture { model.selected = entry.id; showDeclaration = false; showReflection = false }
                        // Drag to reorder within a day; the date still decides the order between days.
                        .draggable(entry.id)
                        .dropDestination(for: String.self) { ids, _ in
                            guard let id = ids.first, model.entries.first(where: { $0.id == id })?.date == entry.date else { return false }
                            withAnimation { model.place(id, onto: entry, flipped: oldestFirst) }
                            return true
                        }
                        .contextMenu {
                            Button("Rename") { newName = entry.purpose; renaming = entry }
                            if model.neighbour(of: entry, up) != nil { Button("Move Up") { model.move(entry, up) } }
                            if model.neighbour(of: entry, -up) != nil { Button("Move Down") { model.move(entry, -up) } }
                            Button("Delete", role: .destructive) { deleting = entry.id }
                        }
            
                    }
                }
            }
            Menu {
                SwiftUI.Section("Declaration and reflection") {
                    Button(copied == "reflection" ? "Copied" : "Copy as LaTeX") { copyReflection() }
                    Button(copied == "reflection-text" ? "Copied" : "Copy as Text") { copyReflection(as: "text") }
                    Button("Save as a Separate Page") { saveReflection() }
                }
                SwiftUI.Section("Full record") {
                    Button(copied == "markdown" ? "Copied" : "Copy as Markdown") { copy("markdown") }
                    Button("Save as LaTeX") { saveLatex() }
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .fixedSize()
            .help("The declaration and reflection, or the full record for an appendix")
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)  // fills its column, so it doesn't shift when the editor changes
        .padding(.horizontal, 14)
    }

    private var declaration: some View {
        DisclosureView(project: model.filter, refreshEntries: { await model.refreshNow() })
    }

    private func flash(_ what: String) {
        copied = what
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if copied == what { copied = "" } }
    }

    private func copy(_ format: String) {
        Task {
            guard let text = await model.export(format) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            flash(format)
        }
    }

    private var reflectionQuery: String { model.filter.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }

    /// The declaration and reflection, to paste where you want them: LaTeX, or plain text for Word or Markdown.
    private func copyReflection(as format: String = "latex") {
        Task {
            guard let data = await API.request("ai-log/reflection/export?project=\(reflectionQuery)&format=\(format)", timeout: 10),
                  let text = String(data: data, encoding: .utf8) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            flash(format == "text" ? "reflection-text" : "reflection")
        }
    }

    /// Or as a page of its own, a .tex file starting with \newpage, for \input.
    private func saveReflection() {
        Task {
            guard let data = await API.request("ai-log/reflection/export?project=\(reflectionQuery)&page=true", timeout: 10),
                  let text = String(data: data, encoding: .utf8) else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "declaration-and-reflection.tex"
            guard panel.runModal() == .OK, let file = panel.url else { return }
            try? text.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    private func saveLatex() {
        Task {
            guard let text = await model.export("latex") else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "ai-use.tex"
            guard panel.runModal() == .OK, let file = panel.url else { return }
            try? text.write(to: file, atomically: true, encoding: .utf8)
        }
    }
}

struct AIUseEditor: View {

    @ObservedObject var model: AIUseModel
    @State var entry: AIUse
    @Binding var armed: Bool

    private var date: Binding<Date> {
        Binding(get: {
            let format = DateFormatter()
            format.dateFormat = "yyyy-MM-dd"
            return format.date(from: entry.date) ?? Date()
        }, set: { value in
            let format = DateFormatter()
            format.dateFormat = "yyyy-MM-dd"
            entry.date = format.string(from: value)
        })
    }

    var body: some View {
        Page {
            // The title is what it was used for: that's what tells entries apart, not the tool.
            HStack(alignment: .firstTextBaseline) {
                PageTitle(placeholder: "What you used it for", text: $entry.purpose)
                HistoryButton(id: entry.id, name: entry.purpose)
            }
            DetailsRow {
                DateDetail(date: date)
                DetailDivider()
                ProjectDetail(project: $entry.project, projects: model.projects)
                DetailDivider()
                TextDetail(symbol: "sparkles", placeholder: "AI tool", text: $entry.tool)
                DetailDivider()
                TextDetail(symbol: "tag", placeholder: "Version", text: $entry.version)
            }
            .padding(.top, 10)
            Hairline().padding(.vertical, 22)
            VStack(alignment: .leading, spacing: 24) {
                PageSection("What you asked") { MarkdownField(placeholder: "The substantive part of your prompt", text: $entry.prompt) }
                PageSection("What it gave you") { MarkdownField(placeholder: "A short summary, or the key part of its answer", text: $entry.response) }
                PageSection("How you checked it") { MarkdownField(placeholder: "Worked each step by hand, re-ran the code, found the references…", text: $entry.checked) }
            }
            HStack {
                Spacer()
                DeleteLink(title: "Delete entry", armed: $armed) { model.delete(entry.id) }
            }
            .padding(.top, 32)
        }
        .onChange(of: entry) { _, changed in model.save(changed) }
    }
}


/// The disclosure: a short statement drafted from the log (facts only: which tools, used for what,
/// how checked), in the format chosen, and editable. Edits are kept until a fresh draft is asked for.
struct DisclosureView: View {

    let project: String
    let refreshEntries: () async -> Bool
    @State private var refreshing = false
    @State private var refreshed = ""   // when it last was, or that it couldn't be
    @State private var format = "statement"
    @State private var text = ""
    @State private var edited = false
    @State private var drafted = ""       // the draft from the log, to tell a real edit from a click
    @State private var given = ""
    @State private var unused = ""
    @State private var opening = ""
    @State private var savingOpening: Task<Void, Never>?
    @State private var savingWording: Task<Void, Never>?
    @State private var groups: [[String: Any]] = []
    @State private var referee: [String: Any]?   // Referee's own checks, listed automatically unless removed
    @State private var entries = 0
    @State private var editing = false
    @State private var touched = Date.distantPast   // when something was last changed here
    @State private var copied = false
    @State private var saving: Task<Void, Never>?
    @FocusState private var focused: Bool

    private let formats = [("statement", "Short statement"), ("by-tool", "By tool"), ("table", "Table"), ("given", "Wording you've been given")]

    var body: some View {
        Page {
            if project == "all" || project == "none" {
                Text("Choose a project above: each has its own disclosure.").foregroundStyle(.secondary)
            } else {
                Text("AI use disclosure").font(Fonts.heading(28, .regular))
                DetailsRow {
                    Detail(symbol: "folder") { Text(project) }
                    DetailDivider()
                    Detail(symbol: "list.bullet") { Text(entries == 1 ? "From 1 log entry" : "From \(entries) log entries") }
                    if edited {
                        DetailDivider()
                        Detail(symbol: "pencil") { Text("Edited by you") }
                    }
                }
                .padding(.top, 8)

                // An opening paragraph for this project, above the disclosure in any format but the
                // given wording (which has its own): an own-work statement, say.
                if format != "given" {
                    PageSection("Opening (optional)") {
                        PlainText(placeholder: "A paragraph to put first", text: $opening)
                            .onChange(of: opening) { _, value in keepOpening(value) }
                    }
                    .padding(.top, 18)
                }

                // A compact menu: four long tabs couldn't shrink, and pushed the page wider than its space.
                HStack(spacing: 8) {
                    Text("Format").foregroundStyle(.secondary)
                    Menu {
                        Picker("Format", selection: Binding(get: { format }, set: { choose($0) })) {
                            ForEach(formats, id: \.0) { Text($0.1).tag($0.0) }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: {
                        Text(formats.first { $0.0 == format }?.1 ?? "Short statement")
                    }
                    .fixedSize()
                }
                .padding(.top, 18)

                if format == "given" {
                    VStack(alignment: .leading, spacing: 18) {
                        PageSection("Wording when AI was used") {
                            PlainText(placeholder: "Paste it here, with {tools}, {system}, {purposes} and {checks} where your log should go", text: $given)
                                .onChange(of: given) { _, _ in keepWording() }
                        }
                        PageSection("Wording when AI wasn't used") {
                            PlainText(placeholder: "Paste it here", text: $unused)
                                .onChange(of: unused) { _, _ in keepWording() }
                        }
                    }
                    .padding(.top, 16)
                }

                // The statement: formatted, click to edit; your edits are kept.
                Group {
                    if editing {
                        TextField("", text: $text, axis: .vertical)
                            .textFieldStyle(.plain)
                            .paragraphs()
                            .lineSpacing(4)
                            .focused($focused)
                            .onChange(of: text) { _, value in keep(value) }
                            .onChange(of: focused) { _, now in if !now { editing = false } }
                    } else {
                        MarkdownView(text: text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture { editing = true; focused = true }
                            // Usable with VoiceOver and the keyboard too, not only a click.
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction(named: "Edit") { editing = true; focused = true }
                            .help("Click to edit")
                    }
                }
                .padding(16)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.13)))
                .padding(.top, 14)

                HStack(spacing: 14) {
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                    }
                    Button { refreshNow() } label: { Label("Refresh log", systemImage: "arrow.clockwise") }
                        .disabled(refreshing)
                    Button("Draft again from the log") { send(["redraft": true]) }
                    if !refreshed.isEmpty { Text(refreshed).font(Scaled.style(10, .regular)).foregroundStyle(.secondary) }
                    Spacer()
                    if edited { Text("Your edits are kept until you draft again").font(Scaled.style(10, .regular)).foregroundStyle(.secondary) }
                }
                .padding(.top, 10)

                if !groups.isEmpty || referee != nil {
                    Hairline().padding(.top, 26)
                    FieldLabel("From your log").padding(.top, 16).padding(.bottom, 6)
                    ForEach(groups.indices, id: \.self) { i in
                        let g = groups[i]
                        // Referee's own row is drawn below, with its button.
                        if referee == nil || g["name"] as? String != referee?["name"] as? String {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(g["name"] as? String ?? "").fontWeight(.medium)
                                ForEach((g["purposes"] as? [String] ?? []), id: \.self) { p in
                                    Text("· " + p).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    }
                    if let referee {
                        let included = referee["included"] as? Bool ?? true
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(referee["name"] as? String ?? "Referee").fontWeight(.medium)
                                    .foregroundStyle(included ? .primary : .secondary)
                                Text(included ? "· " + (referee["purpose"] as? String ?? "") : "Not in the disclosure")
                                    .foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 12)
                            Button(included ? "Remove from disclosure" : "Add to disclosure") { send(["referee": !included]) }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
        }
        .task(id: project) {
            refreshed = ""
            await load()
            // Kept up to date with the log while it's open.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled { await refresh() }
            }
        }
        .onChange(of: given) { _, _ in touched = Date() }
        .onChange(of: unused) { _, _ in touched = Date() }
        .onChange(of: opening) { _, _ in touched = Date() }
        .onChange(of: text) { _, _ in touched = Date() }
    }

    /// The log and the disclosure, read again now; anything typed here is saved first.
    private func refreshNow() {
        refreshing = true
        Task {
            let asked = project
            let failed = { refreshed = "Couldn't reach Referee"; refreshing = false }
            await savingWording?.value
            await savingOpening?.value
            if saving != nil {
                saving?.cancel()
                guard await API.post("ai-log/disclosure", ["project": asked, "text": text]) != nil else {
                    keep(text)   // tried again shortly, and kept on screen
                    return failed()
                }
                saving = nil
            }
            let listed = await refreshEntries()
            guard let found = await API.get("ai-log/disclosure?project=\(query)") else { return failed() }
            guard asked == project else { refreshing = false; return }
            guard saving == nil else { refreshing = false; return }   // typed meanwhile
            guard listed else { return failed() }
            editing = false
            focused = false
            apply(found)
            refreshed = "Updated \(Date().formatted(date: .omitted, time: .shortened))"
            refreshing = false
        }
    }

    /// Text changed here and not saved yet. (Just clicked into, it's still the draft, and can be replaced.)
    private var typing: Bool { saving != nil || (editing && text != drafted) }

    /// The disclosure as it is now, unless something is being typed or has just been changed here.
    private func refresh() async {
        guard !typing, touched.timeIntervalSinceNow < -3 else { return }
        let before = touched
        let found = await API.get("ai-log/disclosure?project=\(query)")
        guard !Task.isCancelled, !typing, before == touched else { return }
        apply(found)
    }

    private var query: String { project.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }

    private func apply(_ found: [String: Any]?) {
        guard let found else { return }
        format = found["format"] as? String ?? "statement"
        text = found["text"] as? String ?? ""
        drafted = found["draft"] as? String ?? text
        edited = found["edited"] as? Bool ?? false
        given = found["given"] as? String ?? given
        unused = found["unused"] as? String ?? unused
        if savingOpening == nil { opening = found["opening"] as? String ?? opening }
        groups = found["groups"] as? [[String: Any]] ?? []
        referee = found["referee"] as? [String: Any]
        entries = found["entries"] as? Int ?? 0
    }

    private func load() async { apply(await API.get("ai-log/disclosure?project=\(query)")) }

    /// Shows another format: each keeps its own edits, so nothing is lost by switching.
    private func choose(_ value: String) {
        editing = false
        send(["format": value])
    }

    private func send(_ change: [String: Any]) {
        touched = Date()
        let waiting = saving != nil && change["redraft"] == nil ? text : nil
        saving?.cancel()
        saving = nil
        editing = false
        focused = false
        Task {
            if let waiting { _ = await API.post("ai-log/disclosure", ["project": project, "text": waiting]) }
            apply(await API.post("ai-log/disclosure", ["project": project].merging(change) { $1 }))
        }
    }

    /// Saves the given wording shortly after typing stops, without putting older text back in the boxes.
    private func keepWording() {
        savingWording?.cancel()
        savingWording = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            let (typedGiven, typedUnused) = (given, unused)
            apply(await API.post("ai-log/disclosure", ["project": project, "given": typedGiven, "unused": typedUnused]))
            if given != typedGiven || unused != typedUnused { (given, unused) = (typedGiven, typedUnused) }
        }
    }

    /// Saves the opening paragraph shortly after typing stops, then shows the drafts with it.
    private func keepOpening(_ value: String) {
        savingOpening?.cancel()
        savingOpening = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            apply(await API.post("ai-log/disclosure", ["project": project, "opening": value]))
            savingOpening = nil
        }
    }

    /// Saves edits shortly after typing stops.
    private func keep(_ value: String) {
        guard edited || value != drafted else { return }   // a click into the box isn't an edit
        edited = true
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            _ = await API.post("ai-log/disclosure", ["project": project, "text": value])
            if !Task.isCancelled { saving = nil }
        }
    }
}


/// The reflection on your work, for the separate page with the declaration: the project's own
/// questions (a brief's, or two general ones to start), answered in your own words, with your own
/// record beside them for reference. Nothing is written for you; Check asks questions about your
/// draft and never rewrites it.
struct ReflectionView: View {

    struct Question: Identifiable, Equatable {
        var id = UUID()
        var question: String
        var answer: String
    }

    let project: String
    let entries: [AIUse]
    @State private var questions: [Question] = []
    @State private var record: [String: Any] = [:]
    @State private var loaded = false
    @State private var editingQuestions = false
    @State private var saving: Task<Void, Never>?
    @State private var feedback: String?
    @State private var checking = false
    @State private var meetings: [[String: Any]] = []
    @State private var told: [[String: Any]] = []
    @State private var commits: [[String: Any]] = []

    var body: some View {
        Page {
            if project == "all" || project == "none" {
                Text("Choose a project above: each has its own reflection.").foregroundStyle(.secondary)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text("Reflection on your work").font(Fonts.heading(28, .regular))
                    Spacer()
                    Button(editingQuestions ? "Done" : "Edit Questions") { editingQuestions.toggle() }
                        .buttonStyle(.borderless)
                        .help("Set this project's own questions, such as the ones its brief asks")
                }
                Text(counts)
                    .font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                    .padding(.top, 2)
                Hairline().padding(.vertical, 22)
                VStack(alignment: .leading, spacing: 24) {
                    if editingQuestions {
                        questionEditor
                    } else {
                        ForEach($questions) { $q in
                            PageSection(q.question.isEmpty ? "Question" : q.question) {
                                MarkdownField(placeholder: "Your answer", text: $q.answer)
                            }
                        }
                        if questions.isEmpty {
                            Text("No questions yet. Edit Questions to add this project's.").foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            Button("Check My Reflection") { check() }.glassButton().disabled(checking || questions.isEmpty)
                            if checking { ProgressView().controlSize(.small) }
                        }
                        if let feedback {
                            Text(feedback).font(Scaled.style(12, .regular)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(10)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    PageSection("Your record, for reference") { recordList }
                }
            }
        }
        .task { await load() }
        .onChange(of: questions) { _, _ in keep() }
    }

    /// "4 meetings · 2 pieces of feedback · 6 AI use entries": what there is to write from.
    private var counts: String {
        let parts = [("meetings", "meeting", "meetings"), ("feedback", "piece of feedback", "pieces of feedback"), ("ai_use", "AI use entry", "AI use entries")]
            .map { key, one, many -> String in
                let n = record[key] as? Int ?? 0
                return "\(n) \(n == 1 ? one : many)"
            }
        return "Beside your answers: " + parts.joined(separator: " · ")
    }

    /// The questions themselves, to match the brief: reworded, added or removed. Answers stay with their question.
    private var questionEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            FieldLabel("This project's questions")
            ForEach($questions) { $q in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    PlainText(placeholder: "Question", text: $q.question)
                    Button { questions.removeAll { $0.id == q.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(q.answer.isEmpty ? "Remove this question" : "Remove this question and its answer")
                }
                Hairline()
            }
            Button { questions.append(Question(question: "", answer: "")) } label: { Label("Add Question", systemImage: "plus") }
                .buttonStyle(.borderless)
                .padding(.top, 4)
        }
    }

    /// Your AI use entries, this project's meetings and the feedback you've had, oldest first: what you did, to write from.
    private var recordList: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(entries.filter { !$0.isBlank }.sorted { $0.date != $1.date ? $0.date < $1.date : $0.rank < $1.rank }) { entry in
                (Text(entry.day).foregroundStyle(.secondary) + Text(" · " + (entry.purpose.isEmpty ? "AI use" : entry.purpose)))
                    .font(Scaled.style(12, .regular))
            }
            // Your commits to this project's repositories (added on the Academic side with it).
            ForEach(Array(commits.enumerated()), id: \.offset) { _, c in
                let name = (c["repo"] as? String ?? "").split(separator: "/").last.map(String.init) ?? ""
                let mine = c["mine"] as? Int ?? 0, total = c["total"] as? Int ?? 0
                let span = [c["first"] as? String, c["last"] as? String].compactMap { $0 }.map { Meeting(date: $0).day }
                let places = (c["places"] as? [String] ?? []).joined(separator: " and ")
                Text("GitHub · \(name): \(mine) of your commits out of \(total)"
                     + (span.count == 2 ? ", \(span[0]) to \(span[1])" : "")
                     + (places.isEmpty ? "" : ", mostly in \(places)"))
                    .font(Scaled.style(12, .regular)).foregroundStyle(.secondary)
            }
            ForEach(Array(meetings.enumerated()), id: \.offset) { _, meeting in
                Text("Meeting · " + [meeting["date"] as? String, meeting["title"] as? String].compactMap { $0 }.joined(separator: " · "))
                    .font(Scaled.style(12, .regular)).foregroundStyle(.secondary)
            }
            ForEach(Array(told.enumerated()), id: \.offset) { _, piece in
                Text("Feedback · " + [piece["date"] as? String, piece["title"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(Scaled.style(12, .regular)).foregroundStyle(.secondary)
            }
        }
    }

    private var query: String { project.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }

    private func load() async {
        let saved = await API.getPath("ai-log/reflection?project=\(query)") ?? [:]
        questions = (saved["questions"] as? [[String: Any]] ?? []).map {
            Question(question: $0["question"] as? String ?? "", answer: $0["answer"] as? String ?? "")
        }
        record = saved["record"] as? [String: Any] ?? [:]
        meetings = await API.getList("meetings?project=\(query)")
        told = await API.getList("past-feedback?project=\(query)")
        commits = await API.getList("github/contribution?project=\(query)")
        loaded = true
    }

    private var payload: [String: Any] {
        ["project": project, "questions": questions.map { ["question": $0.question, "answer": $0.answer] }]
    }

    /// Saved shortly after typing stops.
    private func keep() {
        guard loaded else { return }
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            _ = await API.post("ai-log/reflection", payload)
        }
    }

    private func check() {
        checking = true
        Task {
            _ = await API.post("ai-log/reflection", payload)
            let found = await API.post("ai-log/reflection/check", ["project": project], timeout: 60)
            feedback = found?["feedback"] as? String ?? "Couldn't check it. Try again."
            checking = false
        }
    }
}


/// A Claude or ChatGPT export chosen for import.
struct ChatExport: Identifiable {
    let path: String
    var id: String { path }
}

/// The chats in a Claude or ChatGPT export, to tick the ones that belong to a project. Each one ticked
/// becomes an AI use entry with its date, tool, title and first question and answer; how you checked
/// it is yours to add. The file is read on this Mac only.
struct ChatImportSheet: View {

    let path: String
    @State var project: String
    let projects: [String]
    let done: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var chats: [[String: Any]] = []
    @State private var ticked: Set<String> = []
    @State private var search = ""
    @State private var state = "reading"   // "reading", "ready", "failed"

    private var shown: [[String: Any]] {
        let words = search.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return chats }
        return chats.filter { chat in
            let text = "\(chat["title"] as? String ?? "") \(chat["prompt"] as? String ?? "")".lowercased()
            return words.allSatisfy(text.contains)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import AI use").font(Fonts.heading(22, .regular))
            Text("Tick the chats that belong to this project. Each becomes an entry with its date, title, and first question and answer, for you to add how you checked it.")
                .font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Picker("Project", selection: $project) {
                    Text("No project").tag("none")
                    ForEach(projects, id: \.self) { Text($0).tag($0) }
                }
                .fixedSize()
                Spacer()
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(width: 200)
            }
            Group {
                switch state {
                case "reading":
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case "failed":
                    Text("That isn't a Claude or ChatGPT export. Choose the .zip file they emailed you, or the conversations.json inside it.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                default:
                    List(shown.indices, id: \.self) { i in row(shown[i]) }
                        .listStyle(.inset)
                }
            }
            .frame(minHeight: 320)
            HStack {
                Text(ticked.count == 1 ? "1 chat ticked" : "\(ticked.count) chats ticked").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(ticked.count == 1 ? "Import 1 Chat" : "Import \(ticked.count) Chats") { importTicked() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(ticked.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .task { await read() }
    }

    private func row(_ chat: [String: Any]) -> some View {
        let id = chat["id"] as? String ?? ""
        let imported = chat["imported"] as? Bool ?? false
        return Toggle(isOn: Binding(get: { ticked.contains(id) }, set: { if $0 { ticked.insert(id) } else { ticked.remove(id) } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text((chat["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled chat").lineLimit(1)
                Text([Meeting(date: chat["date"] as? String ?? "").day, chat["tool"] as? String ?? "",
                      imported ? "already imported" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(Scaled.style(10, .regular)).foregroundStyle(.secondary)
            }
        }
        .disabled(imported)
    }

    private func read() async {
        let found = await API.post("ai-log/import/read", ["path": path], timeout: 120)
        guard found?["ok"] as? Bool == true else { state = "failed"; return }
        chats = found?["chats"] as? [[String: Any]] ?? []
        if project.isEmpty { project = "none" }
        state = "ready"
    }

    private func importTicked() {
        Task {
            let result = await API.post("ai-log/import", ["path": path, "project": project, "ids": Array(ticked)], timeout: 120)
            done(result?["ids"] as? [String] ?? [])
            dismiss()
        }
    }
}
