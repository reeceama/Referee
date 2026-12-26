import AppKit
import SwiftUI

/// Apple Pages: while Pages is in front with a document open, Referee reads the document's text every
/// few seconds (Pages can be read by script, but gives apps no way to add comments or marks) and checks
/// each new sentence. What it finds shows in a small panel beside Pages: what's backed and by what, and
/// what needs a look. Nothing is written into the document. Clicking a sentence puts it in the Mac's
/// Find, so ⌘G in Pages goes to it.
@MainActor
final class PagesWatcher: ObservableObject {

    static let shared = PagesWatcher()
    static let bundle = "com.apple.iWork.Pages"

    @Published var title = ""
    @Published var sentences: [[String: Any]] = []
    @Published var waiting = 0
    @Published var problem: String?

    private var timer: Timer?
    private var lastText = ""
    private var panel: NSPanel?
    private var closedFor: String?   // the document whose panel was closed: it stays closed until another one

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in PagesWatcher.shared.tick() }
        }
        NotificationCenter.default.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                               object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { PagesWatcher.shared.frontChanged(app?.bundleIdentifier) }
        }
    }

    private var pagesInFront: Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.bundle }

    /// Shown beside Pages; hidden when you go to another app (Referee itself aside).
    private func frontChanged(_ bundle: String?) {
        if bundle == Self.bundle { tick() } else if bundle != Bundle.main.bundleIdentifier { panel?.orderOut(nil) }
    }

    private func tick() {
        // Only while Pages is in front: never opens Pages, and leaves it alone when you're elsewhere.
        guard pagesInFront else { return }
        guard let (name, text) = read() else { panel?.orderOut(nil); return }
        if name != title { title = name; sentences = []; waiting = 0; lastText = "" }
        if text == lastText && waiting == 0 { show(); return }
        lastText = text
        Task {
            guard let found = await API.post("pages/document", ["title": name, "text": text], timeout: 20) else { return }
            sentences = found["sentences"] as? [[String: Any]] ?? []
            waiting = found["waiting"] as? Int ?? 0
            show()
        }
    }

    /// The front document's name and text, through Pages' scripting. The first time, macOS asks whether
    /// Referee may control Pages.
    private func read() -> (String, String)? {
        let source = """
        tell application id "\(Self.bundle)"
            if (count of documents) is 0 then return ""
            set d to front document
            return (name of d) & (ASCII character 1) & (body text of d)
        end tell
        """
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue else {
            if let error, (error[NSAppleScript.errorNumber] as? Int) == -1743 {
                problem = "Referee can't read Pages. Allow it in System Settings → Privacy & Security → Automation → Referee."
            }
            return nil
        }
        problem = nil
        let parts = result.components(separatedBy: "\u{1}")
        guard parts.count >= 2 else { return nil }
        return (parts[0], parts.dropFirst().joined(separator: "\u{1}"))
    }

    func close() {
        closedFor = title
        panel?.orderOut(nil)
    }

    private func show() {
        guard pagesInFront, closedFor != title else { return }
        if panel == nil {
            let made = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 460),
                               styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                               backing: .buffered, defer: false)
            made.title = "Referee"
            made.level = .floating
            made.hidesOnDeactivate = false
            made.isReleasedWhenClosed = false
            made.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            made.contentView = NSHostingView(rootView: PagesPanelView(watcher: self))
            if let screen = NSScreen.main?.visibleFrame {
                made.setFrameTopLeftPoint(NSPoint(x: screen.maxX - 320, y: screen.maxY - 40))
            }
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: made, queue: .main) { _ in
                MainActor.assumeIsolated { PagesWatcher.shared.closedFor = PagesWatcher.shared.title }
            }
            panel = made
        }
        panel?.orderFront(nil)
    }

    /// A .pages file's text, for VAR: read through Pages, which opens it if it isn't open already, and
    /// closes it again without saving.
    static func text(of url: URL) async -> String? {
        let path = url.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        tell application id "\(bundle)"
            set wasOpen to false
            repeat with d in documents
                try
                    if (POSIX path of (file of d as alias)) is "\(path)" then set wasOpen to true
                end try
            end repeat
            set d to open (POSIX file "\(path)")
            set t to body text of d
            if not wasOpen then close d saving no
            return t
        end tell
        """
        var error: NSDictionary?
        return NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue
    }

    /// Puts the sentence's opening words in the Mac's Find and brings Pages forward: ⌘G goes to it.
    func find(_ sentence: String) {
        let words = sentence.split(separator: " ").prefix(8).joined(separator: " ")
        let find = NSPasteboard(name: .find)
        find.clearContents()
        find.setString(words, forType: .string)
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle).first?.activate()
    }
}


/// The panel: what needs a look first, then what's backed, each with its sentence.
struct PagesPanelView: View {

    @ObservedObject var watcher: PagesWatcher
    @State private var copied = ""

    /// [kind, message] for a result: "warn" or "bad" need a look; "good" is backed.
    private func notes(_ r: [String: Any]) -> [(String, String)] {
        let source = r["source"] as? [String: Any] ?? [:]
        let name = (source["name"] as? String) ?? (source["title"] as? String) ?? "a source"
        var out: [(String, String)] = []
        guard r["match"] as? Bool == true else {
            if r["needs_source"] as? Bool == true { out.append(("warn", "Needs a source: nothing you've read supports it.")) }
            return out
        }
        let quote = (r["quote"] as? String).map { " It says: “\($0)”" } ?? ""
        switch r["label"] as? String {
        case "supports":
            let where_ = [r["statement"] as? String, (r["page"] as? Int).map { "p. \($0)" }].compactMap { $0 }.filter { !$0.isEmpty }
            out.append(("good", "Backed by \(name)" + (where_.isEmpty ? "." : ", \(where_.joined(separator: ", ")).")))
            if let strong = r["overstated"] as? String, !strong.isEmpty { out.append(("warn", "Stated more strongly than the source. \(strong)\(quote)")) }
        case "contradicts":
            out.append(("bad", "\(name) says otherwise.\(quote)"))
        default: break
        }
        if r["misquote"] as? Bool == true { out.append(("bad", "The quotation doesn't match the source.\(quote)")) }
        for figure in r["wrong_numbers"] as? [String] ?? [] { out.append(("warn", "“\(figure)” doesn't appear in the source.")) }
        return out
    }

    private var rows: [(sentence: String, notes: [(String, String)], cite: String)] {
        let all = watcher.sentences.compactMap { item -> (String, [(String, String)], String)? in
            let r = item["result"] as? [String: Any] ?? [:]
            let found = notes(r)
            return found.isEmpty ? nil : (item["sentence"] as? String ?? "", found, r["cite"] as? String ?? "")
        }
        // What needs a look first, then what's backed, each in the order written.
        return all.filter { $0.1.contains { $0.0 != "good" } } + all.filter { !$0.1.contains { $0.0 != "good" } }
    }

    var body: some View {
        let shown = rows
        let flagged = shown.filter { $0.notes.contains { $0.0 != "good" } }.count
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(watcher.title.isEmpty ? "Pages" : watcher.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(watcher.waiting > 0 ? "Checking \(watcher.waiting) more sentence\(watcher.waiting == 1 ? "" : "s")"
                     : "\(watcher.sentences.count) checked · \(flagged) to look at")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            if let problem = watcher.problem {
                Text(problem).font(.system(size: 12)).foregroundStyle(.secondary).padding(12)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if shown.isEmpty && watcher.problem == nil {
                        Text(watcher.waiting > 0 ? "Checking your sentences against your reading." : "Nothing to show yet. Sentences backed by your reading, or needing a look, appear here as you write.")
                            .font(.system(size: 12)).foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 5) {
                            Text("“\(row.sentence)”").font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(3)
                                .contentShape(Rectangle())
                                .onTapGesture { watcher.find(row.sentence) }
                                .help("Find it in Pages: then press ⌘G")
                            ForEach(Array(row.notes.enumerated()), id: \.offset) { _, note in
                                HStack(alignment: .top, spacing: 7) {
                                    Rectangle().fill(note.0 == "good" ? Color.green : note.0 == "bad" ? Color.red : Color.orange).frame(width: 3)
                                    Text(note.1).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if !row.cite.isEmpty && row.notes.first?.0 == "good" {
                                HStack(spacing: 6) {
                                    Text(row.cite).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                                    Button(copied == row.sentence ? "Copied" : "Copy") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(row.cite, forType: .string)
                                        copied = row.sentence
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(.vertical, 9)
                        Divider()
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .frame(minWidth: 260, minHeight: 200)
    }
}
