import CoreLocation
import EventKit
import Foundation

/// Every active project's due date and deadlines, in a calendar of their own, "Referee", made in
/// iCloud when you use it, or a calendar you choose (Google's, say, which doesn't let apps make calendars).
/// Fantastical and Calendar then show them on your iPhone too. Each has the alerts chosen in Settings (two
/// weeks and one week before, at 9:00, to start with), which your calendar app raises: Referee sends no
/// notifications of its own. Referee only adds and removes its own events, marked with a referee:// link;
/// switching the setting off removes them, and the calendar too if Referee made it.
@MainActor
final class DeadlineCalendar {

    static let shared = DeadlineCalendar()
    static let title = "Referee"

    /// Days before each deadline to be alerted, and the time of day, as chosen in Settings.
    static var alertDays: [Int] {
        get { UserDefaults.standard.array(forKey: "deadlineAlertDays") as? [Int] ?? [14, 7] }
        set { UserDefaults.standard.set(newValue, forKey: "deadlineAlertDays") }
    }
    static var alertTime: DateComponents {
        get {
            let saved = UserDefaults.standard.array(forKey: "deadlineAlertTime") as? [Int] ?? [9, 0]
            return DateComponents(hour: saved.first ?? 9, minute: saved.count > 1 ? saved[1] : 0)
        }
        set { UserDefaults.standard.set([newValue.hour ?? 9, newValue.minute ?? 0], forKey: "deadlineAlertTime") }
    }

    private let store = EKEventStore()
    private var timer: Timer?
    private var saved: String? {
        get { UserDefaults.standard.string(forKey: "deadlineCalendar") }
        set { UserDefaults.standard.set(newValue, forKey: "deadlineCalendar") }
    }
    /// Whether Referee made the calendar (so may remove it), or you chose one of your own.
    private var made: Bool {
        get { UserDefaults.standard.object(forKey: "deadlineCalendarMade") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "deadlineCalendarMade") }
    }

    /// Brought up to date once Referee's server answers (it starts with the app, a few seconds later), then every ten minutes.
    func start() {
        Task {
            for _ in 0..<20 {
                if await API.get("calendar-feed") != nil { break }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            _ = await sync()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            Task { @MainActor in _ = await DeadlineCalendar.shared.sync() }
        }
    }

    /// Makes the calendar match Referee's dates, or removes it when the setting is off. Returns a problem to show, if any.
    func sync() async -> String? {
        guard let settings = await API.get("calendar-feed") else { return nil }   // Referee's server isn't running yet
        let on = settings["on"] as? Bool ?? false
        if !on && saved == nil { return nil }
        guard (try? await store.requestFullAccessToEvents()) == true else {
            return "Referee can't use your calendars. Allow it in System Settings → Privacy & Security → Calendars."
        }
        // Just allowed: the store doesn't see your accounts until it's refreshed.
        if store.sources.isEmpty { store.reset() }
        if !on {
            if let id = saved, let calendar = store.calendar(withIdentifier: id) {
                if made { try? store.removeCalendar(calendar, commit: true) } else { removeOwnEvents(from: calendar) }
            }
            saved = nil
            return nil
        }
        let made = ownCalendar()
        // What happened, kept by Referee's server so it can be looked at without opening Settings.
        _ = await API.post("calendar-feed/status", ["accounts": store.sources.map { "\($0.title) (\($0.sourceType.rawValue))" },
                                                    "account": made.calendar?.source.title ?? "", "problem": made.problem ?? ""])
        guard let calendar = made.calendar else { return made.problem }
        let wanted = await API.getList("calendar-feed/events")
        let link = { (uid: String) in URL(string: "referee://deadline/\(uid)") }

        // Referee's events in its calendar, two years either side of today, by the link each carries.
        let now = Date()
        let range = store.predicateForEvents(withStart: now.addingTimeInterval(-730 * 86_400),
                                             end: now.addingTimeInterval(730 * 86_400), calendars: [calendar])
        var existing: [String: EKEvent] = [:]
        for event in store.events(matching: range) {
            if let url = event.url?.absoluteString, url.hasPrefix("referee://deadline/") { existing[url] = event }
        }
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd HH:mm"
        var kept = Set<String>()
        for item in wanted {
            guard let uid = item["uid"] as? String, let url = link(uid), let date = item["date"] as? String,
                  let start = day.date(from: "\(date) \(item["time"] as? String ?? "00:00")") else { continue }
            kept.insert(url.absoluteString)
            let allDay = item["time"] as? String == nil
            let title = item["title"] as? String ?? "Deadline"
            let event = existing[url.absoluteString] ?? EKEvent(eventStore: store)
            // The days before chosen in Settings, at the time chosen; none once submitted, or for a time already past.
            let time = Self.alertTime
            let alerts: [Date] = title.hasSuffix("(submitted)") ? [] : Set(Self.alertDays).compactMap { days in
                let day = Calendar.current.date(byAdding: .day, value: -days, to: start) ?? start
                let at = Calendar.current.date(bySettingHour: time.hour ?? 9, minute: time.minute ?? 0, second: 0, of: day) ?? day
                return at > now ? at : nil
            }
            // A task's reminders (when they go to the calendar): minutes before, or arriving at or leaving a place.
            let taskAlarms = (item["alarms"] as? [[String: Any]])?.compactMap(Self.alarm)
            let signature = (item["alarms"] as? [[String: Any]]).map { "referee-alarms:" + String(describing: $0.map { $0.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } }) }
            let alertsNow = (event.alarms ?? []).compactMap(\.absoluteDate).sorted()
            if event.title == title && event.startDate == start && event.isAllDay == allDay && event.calendar == calendar
                && (taskAlarms == nil ? alertsNow == alerts.sorted() : event.notes == signature) { continue }
            event.calendar = calendar
            event.title = title
            event.url = url
            event.isAllDay = allDay
            event.startDate = start
            event.endDate = start   // a moment (or the day itself), not a block of time
            event.availability = .free
            event.alarms = taskAlarms ?? alerts.map { EKAlarm(absoluteDate: $0) }
            if let signature { event.notes = signature }
            try? store.save(event, span: .thisEvent, commit: false)
        }
        for (url, event) in existing where !kept.contains(url) {
            try? store.remove(event, span: .thisEvent, commit: false)
        }
        try? store.commit()
        return nil
    }

    /// One of a task's reminders as an alert: minutes before its time, or on arriving at or leaving a place.
    static func alarm(_ reminder: [String: Any]) -> EKAlarm? {
        if let place = reminder["place"] as? String, let lat = reminder["lat"] as? Double, let lon = reminder["lon"] as? Double {
            let alarm = EKAlarm()
            let location = EKStructuredLocation(title: place)
            location.geoLocation = CLLocation(latitude: lat, longitude: lon)
            location.radius = 150
            alarm.structuredLocation = location
            alarm.proximity = reminder["arriving"] as? Bool == false ? .leave : .enter
            return alarm
        }
        if let minutes = reminder["minutes"] as? Int { return EKAlarm(relativeOffset: TimeInterval(-minutes * 60)) }
        return nil
    }

    /// Which account the calendar is in ("iCloud"), for Settings; nil when there's none yet.
    var account: String? {
        saved.flatMap { store.calendar(withIdentifier: $0) }?.source.title
    }

    /// The calendar in use: its identifier, for the menu in Settings.
    var current: String? { saved }

    /// Calendars Referee could add its events to, by account: [(id, title, account)].
    func choices() -> [(id: String, title: String, account: String)] {
        store.calendars(for: .event)
            .filter { $0.allowsContentModifications && $0.type != .subscription && $0.type != .birthday }
            .map { ($0.calendarIdentifier, $0.title, $0.source.title) }
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    /// Uses one of your calendars instead: Referee's events move there.
    func choose(_ id: String) async -> String? {
        guard id != saved, store.calendar(withIdentifier: id) != nil else { return nil }
        if let old = saved, let calendar = store.calendar(withIdentifier: old) {
            if made { try? store.removeCalendar(calendar, commit: true) } else { removeOwnEvents(from: calendar) }
        }
        saved = id
        made = false
        return await sync()
    }

    /// Referee's events only, from a calendar that's yours.
    private func removeOwnEvents(from calendar: EKCalendar) {
        let now = Date()
        let range = store.predicateForEvents(withStart: now.addingTimeInterval(-730 * 86_400),
                                             end: now.addingTimeInterval(730 * 86_400), calendars: [calendar])
        for event in store.events(matching: range) where event.url?.absoluteString.hasPrefix("referee://deadline/") == true {
            try? store.remove(event, span: .thisEvent, commit: false)
        }
        try? store.commit()
    }

    /// Referee's calendar: the one it made before, or a new one: in iCloud, so it reaches your iPhone, or
    /// else on this Mac only. Other accounts aren't used: Google's, for one, accepts a new calendar on the
    /// Mac and then deletes it when it next syncs.
    private func ownCalendar() -> (calendar: EKCalendar?, problem: String?) {
        let usable = { (c: EKCalendar) in c.source.sourceType == .local || (c.source.sourceType == .calDAV && c.source.title == "iCloud") }
        if let id = saved, let found = store.calendar(withIdentifier: id) {
            if !made || usable(found) { return (found, nil) }
            try? store.removeCalendar(found, commit: true)   // made in another account by an earlier version
            saved = nil
        }
        // One made before whose identifier was lost (Referee reinstalled, say): used again, not doubled.
        if let found = store.calendars(for: .event).first(where: { $0.title == Self.title && $0.allowsContentModifications }) {
            // Yours (one made in Google, say) or Referee's own from before.
            saved = found.calendarIdentifier
            made = usable(found)
            return (found, nil)
        }
        let sources = store.sources
        var tries: [EKSource] = []
        for source in [sources.first { $0.sourceType == .calDAV && $0.title == "iCloud" }] + sources.filter { $0.sourceType == .local } {
            if let source, !tries.contains(where: { $0.sourceIdentifier == source.sourceIdentifier }) { tries.append(source) }
        }
        var problem = "Choose a calendar for your deadlines below. Google doesn't let apps make calendars, so make one called \(Self.title) at calendar.google.com first, or switch on Calendars for iCloud in System Settings."
        for source in tries {
            let calendar = EKCalendar(for: .event, eventStore: store)
            calendar.title = Self.title
            calendar.source = source
            do {
                try store.saveCalendar(calendar, commit: true)
                saved = calendar.calendarIdentifier
                made = true
                return (calendar, nil)
            } catch {
                problem = "Couldn't make the \(Self.title) calendar in \(source.title): \(error.localizedDescription)"
            }
        }
        return (nil, problem)
    }
}
