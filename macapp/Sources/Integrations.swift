import SwiftUI

/// The services and apps Referee connects to, each shown in its own part of Settings: Zotero in
/// Reading, GitHub in Writing, the calendar in Calendar, and the to-do app that gets meeting action
/// points (one at a time, so a task never lands in two) and Obsidian in Integrations. Tokens are kept in the Keychain.
struct IntegrationsView: View {

    enum Part { case reading, writing, calendar, apps }

    @ObservedObject var model: Model
    var part: Part = .apps
    @State private var tasks: [String: Any] = [:]
    @ObservedObject private var taskFields = TaskFields.shared
    @State private var zotero: [String: Any] = [:]
    @State private var phone: [String: Any] = [:]
    @State private var app = "none"
    @State private var obsidianFolder = WordSettings.obsidianFolder
    @State private var feed: [String: Any] = [:]
    @State private var feedProblem: String?
    @State private var feedRefresh = 0
    // The first and second alert, in days before (0 for none), and the hour they go off.
    @State private var alertDays: [Int] = {
        let saved = DeadlineCalendar.alertDays.sorted(by: >)
        return [saved.first ?? 0, saved.dropFirst().first ?? 0]
    }()
    @State private var alertHour = DeadlineCalendar.alertTime.hour ?? 9
    @State private var savingAlerts: Task<Void, Never>?

    private let apps: [(String, String, String)] = [
        ("none", "None", "Tasks stay in Referee"),
        ("things", "Things 3", "On this Mac. Ticks sync both ways"),
        ("reminders", "Apple Reminders", "On this Mac. Ticks sync both ways"),
        ("todoist", "Todoist", "Needs your Todoist token"),
        ("notion", "Notion", "Needs an integration token and a task database"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            if part == .apps {
            section("Tasks", footer: "Each meeting's tasks go to your to-do app with their deadlines, in a list named after the Referee project. Only one app at a time, so tasks aren't duplicated.") {
                ForEach(apps, id: \.0) { id, name, about in
                    VStack(alignment: .leading, spacing: 8) {
                        Button { choose(id) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: app == id ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(app == id ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name)
                                    Text(about).font(Scaled.style(10, .regular)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if connected(id) { Text("Connected").font(Scaled.style(10, .regular)).foregroundStyle(.green) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if app == id && id == "todoist" { TodoistView().padding(.leading, 28) }
                        if app == id && id == "notion" { NotionView { Task { await refresh() } }.padding(.leading, 28) }
                        if app == id && (id == "things" || id == "reminders") {
                            Text("The first time, macOS asks whether Referee may control \(name). Choose Allow.")
                                .font(Scaled.style(10, .regular)).foregroundStyle(.secondary).padding(.leading, 28)
                        }
                    }
                    .padding(.vertical, 8)
                    if id != apps.last?.0 { Hairline() }
                }
                if let error = tasks["error"] as? String, !error.isEmpty {
                    Text(error).font(Scaled.style(10, .regular)).foregroundStyle(.red).padding(.top, 6)
                }
                if app != "none" {
                    Hairline()
                    HStack {
                        Text("Reminders go to")
                        Spacer()
                        Picker("", selection: Binding(get: { taskFields.remindersTo }, set: { taskFields.setRemindersTo($0) })) {
                            Text("The to-do app").tag("app")
                            Text("Referee's calendar").tag("calendar")
                        }.labelsHidden().fixedSize()
                    }
                    .padding(.vertical, 8)
                    Text(taskFields.remindersTo == "calendar"
                         ? "As alerts in Referee's calendar (under Calendar), so Fantastical and Calendar show them, places included."
                         : "Set on each task, with the to-do app's own reminders.")
                        .font(Scaled.style(10, .regular)).foregroundStyle(.secondary).padding(.bottom, 6)
                }
            }
            .task { await taskFields.load() }

            // The iPhone section returns with the iPhone app (server/phone_sync.py is ready, and off).
            }
            if part == .apps {
            AIAppsSection()
            section("Obsidian", footer: "Referee writes your reading notes (one file per source, with links that open it at the page), meeting notes, and a page for each project (dates, open tasks, decisions) into this folder as Markdown, and keeps them up to date. Edits made to these files in Obsidian are overwritten, so keep your own notes in your own files.") {
                row("Obsidian folder", last: true) {
                    folderControl($obsidianFolder) { WordSettings.obsidianFolder = $0 }
                }
            }

            }
            if part == .reading {
            section("Zotero", footer: zoteroFooter) {
                if let collections = zotero["collections"] as? [[String: Any]] {
                    row("Zotero collection", last: zotero["collection"] as? String == nil) {
                        Menu {
                            Button("None") { setZotero(nil) }
                            Divider()
                            ForEach(collections.indices, id: \.self) { i in
                                Button(collections[i]["name"] as? String ?? "") { setZotero(collections[i]["key"] as? String) }
                            }
                        } label: {
                            Text(collections.first { $0["key"] as? String == zotero["collection"] as? String }?["name"] as? String ?? "None")
                        }
                        .fixedSize()
                    }
                    if zotero["collection"] as? String != nil {
                        row("Adds papers to", last: true) {
                            Text(zotero["project"] as? String ?? "No project").foregroundStyle(.secondary)
                        }
                    }
                } else {
                    row("Zotero", last: true) { Text("Not running").foregroundStyle(.secondary) }
                }
            }

            }
            if part == .writing {
            section("GitHub", footer: "Repositories you add here are linked to a project (Academic) or to your professional work. To practise on one, add it in VAR: on the Academic side, VAR uses your write-up (.tex, R Markdown or Quarto) with its code; on the Professional side, the README, code and notebooks. Each is copied to this Mac read-only and updated every hour. Referee uses the GitHub CLI signed in on this Mac, so it never sees your token, and only reads what you add.") {
                GitHubRepositories()
            }
            }
            if part == .calendar {
            section("Meetings", footer: "In Meetings, the calendar button lists your events from two days ago to a week ahead, from the calendars on this Mac, including Google Calendar: add your Google account in System Settings → Internet Accounts, with Calendars switched on. Referee only reads them. Choosing one starts its notes with the title, date and attendees.") {
                row("Calendar", last: true) { Text("Ready in Meetings").foregroundStyle(.secondary) }
            }
            }
            if part == .calendar {
            section("Deadlines", footer: "Due dates and deadlines from every active project go into a calendar of their own, \(DeadlineCalendar.title), in iCloud when you use it, so Fantastical and Calendar show them on your iPhone too. Each has the alerts set below, which your calendar app raises; submitted deadlines have none. Switching this off removes that calendar.") {
                row("Deadlines in your calendar", last: !(feed["on"] as? Bool ?? false)) {
                    Toggle("Deadlines in your calendar", isOn: Binding(get: { feed["on"] as? Bool ?? false }, set: { on in
                        Task {
                            feed = await API.post("calendar-feed", ["on": on]) ?? feed
                            feedProblem = await DeadlineCalendar.shared.sync()
                        }
                    }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                if let feedProblem {
                    Text(feedProblem).font(Scaled.style(10, .regular)).foregroundStyle(.red)
                }
                if feed["on"] as? Bool ?? false {
                    // The calendar the events go into: Referee's own, or one of yours.
                    row("Calendar") {
                        let choices = DeadlineCalendar.shared.choices()
                        let current = choices.first { $0.id == DeadlineCalendar.shared.current }
                        Menu {
                            ForEach(Array(Set(choices.map(\.account))).sorted(), id: \.self) { account in
                                SwiftUI.Section(account) {
                                    ForEach(choices.filter { $0.account == account }, id: \.id) { choice in
                                        Button(choice.title) { Task { feedProblem = await DeadlineCalendar.shared.choose(choice.id); feedRefresh += 1 } }
                                    }
                                }
                            }
                        } label: {
                            Text(current.map { "\($0.title), \($0.account)" } ?? "Choose")
                        }
                        .fixedSize()
                        .menuOrder(.fixed)
                        .id(feedRefresh)
                    }
                    // Two alerts, as in Calendar, and the hour they go off: raised by the calendar app.
                    ForEach(0..<2, id: \.self) { i in
                        row(i == 0 ? "First alert" : "Second alert") {
                            Picker(i == 0 ? "First alert" : "Second alert", selection: Binding(get: { alertDays[i] }, set: { alertDays[i] = $0; saveAlerts() })) {
                                Text("None").tag(0)
                                Divider()
                                ForEach(Array(Set([1, 2, 3, 7, 14, 21, 28, alertDays[i]]).subtracting([0])).sorted(), id: \.self) { days in
                                    Text(Self.before(days)).tag(days)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    row("Alert time", last: true) {
                        Picker("Alert time", selection: Binding(get: { alertHour }, set: { alertHour = $0; saveAlerts() })) {
                            ForEach(Array(Set(Array(7...22) + [alertHour])).sorted(), id: \.self) { hour in
                                Text(String(format: "%02d:00", hour)).tag(hour)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
            }
        }
        .task { await refresh() }
    }

    private var zoteroFooter: String {
        if zotero["collections"] == nil {
            return "Open Zotero 7 and switch on Settings → Advanced → \"Allow other applications on this computer to communicate with Zotero\". Nothing goes online: Referee reads Zotero on this Mac."
        }
        let imported = zotero["imported"] as? Int ?? 0
        return "Papers added to this Zotero collection join the current project, with the PDF Zotero has for them and Zotero's citation details. \(imported) added so far. Nothing is removed when you delete it in Zotero."
    }

    private func connected(_ id: String) -> Bool {
        switch id {
        case "todoist": return tasks["todoist"] as? Bool ?? false
        case "notion": return (tasks["notion"] as? [String: Any])?["connected"] as? Bool ?? false
        default: return false
        }
    }

    /// "2 weeks before", "3 days before".
    private static func before(_ days: Int) -> String {
        if days % 7 == 0 { return days == 7 ? "1 week before" : "\(days / 7) weeks before" }
        return days == 1 ? "1 day before" : "\(days) days before"
    }

    /// Kept, then the calendar's alerts brought into line shortly after the last change.
    private func saveAlerts() {
        DeadlineCalendar.alertDays = alertDays.filter { $0 > 0 }
        DeadlineCalendar.alertTime = DateComponents(hour: alertHour, minute: 0)
        savingAlerts?.cancel()
        savingAlerts = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            feedProblem = await DeadlineCalendar.shared.sync()
        }
    }

    private func refresh() async {
        tasks = await API.get("tasks") ?? [:]
        app = tasks["app"] as? String ?? "none"
        zotero = await API.get("zotero") ?? [:]
        phone = await API.get("phone") ?? [:]
        feed = await API.get("calendar-feed") ?? [:]
        if feed["on"] as? Bool ?? false { feedProblem = await DeadlineCalendar.shared.sync() }   // and shows where it is
    }

    private func choose(_ id: String) {
        app = id
        Task { tasks = await API.post("tasks", ["app": id]) ?? tasks }
    }

    private func setZotero(_ collection: String?) {
        Task {
            zotero = await API.post("zotero", ["collection": collection ?? "", "project": model.project], timeout: 20) ?? zotero
        }
    }

    // MARK: Layout, matching Settings

    private func section<Content: View>(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Scaled.style(13, .semibold)).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) { content() }.settingsBox()
            if let footer {
                Text(footer).font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            }
        }
    }

    private func row<Control: View>(_ label: String, last: Bool = false, @ViewBuilder control: () -> Control) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(label)
                Spacer()
                control()
            }
            .padding(.vertical, 9)
            if !last { Hairline() }
        }
    }

    private func folderControl(_ folder: Binding<String>, save: @escaping (String) -> Void) -> some View {
        HStack(spacing: 8) {
            if !folder.wrappedValue.isEmpty {
                Text(URL(fileURLWithPath: folder.wrappedValue).lastPathComponent).foregroundStyle(.secondary).help(folder.wrappedValue)
                Button("Clear") { folder.wrappedValue = ""; save("") }
            }
            Button(folder.wrappedValue.isEmpty ? "Choose" : "Change") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.prompt = "Choose"
                panel.message = "Choose a folder inside your Obsidian vault, such as a new folder called Referee."
                if panel.runModal() == .OK, let url = panel.url { folder.wrappedValue = url.path; save(url.path) }
            }
        }
    }
}

/// Notion: an integration token and the task database shared with it.
struct NotionView: View {

    let changed: () -> Void
    @State private var token = ""
    @State private var database = ""
    @State private var message: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField("Integration token", text: $token).textFieldStyle(.roundedBorder)
            TextField("Database link", text: $database).textFieldStyle(.roundedBorder)
            HStack {
                Button(working ? "Checking…" : "Connect") { connect() }.disabled(token.isEmpty || database.isEmpty || working)
                Button("Disconnect") { Task { _ = await API.delete("notion"); changed() } }
            }
            Text(message ?? "Make an integration at notion.so/profile/integrations and copy its token. Open your task database, choose ••• → Connections and add the integration, then copy the database's link. It needs a checkbox column for done; a date column and a column called Project are used if it has them.")
                .font(Scaled.style(10, .regular)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func connect() {
        working = true
        Task {
            let result = await API.post("notion", ["token": token, "database": database], timeout: 20)
            working = false
            if result?["ok"] as? Bool == true {
                message = "Connected to \(result?["name"] as? String ?? "your database")."
                token = ""
                changed()
            } else {
                message = result?["reason"] as? String ?? "Referee isn't running. Open it and try again."
            }
        }
    }
}


/// AI apps connected to Referee's MCP server, so a chat can search the reading and notes and use Scout,
/// VAR and Linesman. Connecting adds Referee to that app's own settings, keeping the rest.
struct AIAppsSection: View {
    @State private var apps: [[String: Any]] = []
    @State private var setup = ""
    @State private var problem: String?
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AI apps").font(Scaled.style(13, .semibold)).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(apps.enumerated()), id: \.offset) { i, app in
                    let id = app["id"] as? String ?? ""
                    let on = app["connected"] as? Bool ?? false
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app["name"] as? String ?? "")
                            Text((on ? "Connected. " : "") + (app["about"] as? String ?? ""))
                                .font(Scaled.style(10, .regular)).foregroundStyle(on ? .green : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if id == "claude-code" && app["installed"] as? Bool != true {
                            Button(copied == id ? "Copied" : "Copy command") { copy(app["command"] as? String ?? "", id) }
                        } else {
                            Button(on ? "Disconnect" : "Connect") { connect(id, !on) }
                        }
                    }
                    .padding(.vertical, 9)
                    if i < apps.count - 1 { Hairline() }
                }
            }
            .settingsBox()
            if let problem {
                Text(problem).font(Scaled.style(11, .regular)).foregroundStyle(.red).padding(.horizontal, 4)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Lets a chat search your reading and notes, and use Scout, VAR and Linesman. It stays on this Mac, and Referee needs to be open. Other apps that use MCP servers:")
                    .font(Scaled.style(11, .regular)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(copied == "setup" ? "Copied" : "Copy setup") { copy(setup, "setup") }
                    .buttonStyle(.link).font(Scaled.style(11, .regular))
            }
            .padding(.horizontal, 4)
        }
        .task { await load() }
    }

    private func show(_ found: [String: Any]?) {
        apps = found?["apps"] as? [[String: Any]] ?? apps
        setup = found?["setup"] as? String ?? setup
    }

    private func load() async { show(await API.get("ai-apps")) }

    private func connect(_ id: String, _ on: Bool) {
        Task {
            let result = await API.post("ai-apps/connect", ["app": id, "on": on], timeout: 60)
            problem = result?["ok"] as? Bool == false ? (result?["reason"] as? String ?? "Couldn't change that.") : nil
            show(result)
        }
    }

    private func copy(_ text: String, _ id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == id { copied = nil } }
    }
}
