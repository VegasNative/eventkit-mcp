import EventKit
import Foundation

/// The calendar tools, backed by EventKit.
///
/// Scope is deliberately small: calendars and events only. No reminders, no
/// contacts, no attendees or invitations, so nothing here can send anyone an
/// email or an invite on the user's behalf.
public final class CalendarTools: ToolProvider {
    private let store = EKEventStore()
    private let dates: DateCodec
    private let maxResults = 300

    public init(dates: DateCodec = DateCodec()) {
        self.dates = dates
    }

    // MARK: - Dispatch

    public func call(_ name: String, arguments a: [String: Any]) async throws -> String {
        guard Self.toolNames.contains(name) else { throw ToolLookupError.unknownTool(name) }
        try await ensureAccess()
        // Drop cached objects so edits made in Calendar.app since the last call
        // are visible. Nothing is held across calls, so this is safe.
        store.reset()

        switch name {
        case "calendar_list_calendars": return listCalendars()
        case "calendar_list_events": return try listEvents(Args(a, dates))
        case "calendar_search_events": return try searchEvents(Args(a, dates))
        case "calendar_get_event": return try getEvent(Args(a, dates))
        case "calendar_create_event": return try createEvent(Args(a, dates))
        case "calendar_update_event": return try updateEvent(Args(a, dates))
        case "calendar_delete_event": return try deleteEvent(Args(a, dates))
        default: throw ToolLookupError.unknownTool(name)
        }
    }

    // MARK: - Access

    private func ensureAccess() async throws {
        let denied = ToolError("""
            Calendar access is off. Open System Settings > Privacy & Security > Calendars \
            and set Claude to "Full Access", then restart Claude.
            """)
        let status = EKEventStore.authorizationStatus(for: .event)

        if #available(macOS 14.0, *) {
            switch status {
            case .fullAccess:
                return
            case .writeOnly:
                throw ToolError("""
                    Claude has "Add Events Only" access, which cannot read the calendar. Open \
                    System Settings > Privacy & Security > Calendars and change Claude to \
                    "Full Access", then restart Claude.
                    """)
            case .notDetermined:
                let granted = (try? await store.requestFullAccessToEvents()) ?? false
                if !granted { throw denied }
                store.reset()
            default:
                throw denied
            }
        } else {
            switch status {
            case .authorized:
                return
            case .notDetermined:
                let granted: Bool = await withCheckedContinuation { c in
                    store.requestAccess(to: .event) { ok, _ in c.resume(returning: ok) }
                }
                if !granted { throw denied }
                store.reset()
            default:
                throw denied
            }
        }
    }

    // MARK: - Tools

    private func listCalendars() -> String {
        let calendars = store.calendars(for: .event).sorted {
            ($0.source.title, $0.title) < ($1.source.title, $1.title)
        }
        if calendars.isEmpty { return "No calendars found." }
        let defaultID = store.defaultCalendarForNewEvents?.calendarIdentifier

        var out = "\(calendars.count) calendar(s):\n"
        for c in calendars {
            out += "\n- \(c.title)\n  id: \(c.calendarIdentifier)\n"
            out += "  account: \(c.source.title) (\(typeName(c.type)))\n"
            out += "  writable: \(c.allowsContentModifications ? "yes" : "no")"
            if c.calendarIdentifier == defaultID { out += "\n  default for new events: yes" }
            out += "\n"
        }
        return out
    }

    private func listEvents(_ a: Args) throws -> String {
        let range = try a.dateRange(startKey: "startDate", endKey: "endDate", required: true)
        let calendars = try a.calendars(in: store)
        let events = fetch(range, calendars)
        if events.isEmpty {
            return "No events between \(dates.day(range.start)) and \(dates.day(range.end.addingTimeInterval(-1)))."
        }
        return render(events, heading: "event(s)")
    }

    private func searchEvents(_ a: Args) throws -> String {
        let query = try a.requiredString("query").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw ToolError("query cannot be empty.") }

        let range: DateInterval
        if a.has("startDate") || a.has("endDate") {
            range = try a.dateRange(startKey: "startDate", endKey: "endDate", required: true)
        } else {
            let today = dates.startOfDay(Date())
            range = DateInterval(start: dates.addingDays(-365, to: today), end: dates.addingDays(366, to: today))
        }
        let calendars = try a.calendars(in: store)

        let needle = query.lowercased()
        let matches = fetch(range, calendars).filter { e in
            [e.title, e.location, e.notes].contains { ($0 ?? "").lowercased().contains(needle) }
        }
        if matches.isEmpty {
            return "No events matching \"\(query)\" between \(dates.day(range.start)) and \(dates.day(range.end.addingTimeInterval(-1)))."
        }
        return render(matches, heading: "event(s) matching \"\(query)\"")
    }

    private func getEvent(_ a: Args) throws -> String {
        let event = try findEvent(a)
        var out = summary(event)
        if let notes = event.notes, !notes.isEmpty { out += "  notes: \(notes)\n" }
        if let url = event.url { out += "  url: \(url.absoluteString)\n" }
        if let rules = event.recurrenceRules, !rules.isEmpty {
            out += "  repeats: \(rules.map(describe).joined(separator: "; "))\n"
        }
        if let alarms = event.alarms, !alarms.isEmpty {
            let parts = alarms.map { alarm -> String in
                if let d = alarm.absoluteDate { return "at \(dates.iso(d))" }
                return "\(Int(-alarm.relativeOffset / 60)) min before"
            }
            out += "  alerts: \(parts.joined(separator: ", "))\n"
        }
        if let attendees = event.attendees, !attendees.isEmpty {
            out += "  attendees: " + attendees.map { "\($0.name ?? "unknown") (\(statusName($0.participantStatus)))" }
                .joined(separator: ", ") + "\n"
            if let organizer = event.organizer { out += "  organizer: \(organizer.name ?? "unknown")\n" }
        }
        out += "  calendar writable: \(event.calendar.allowsContentModifications ? "yes" : "no")\n"
        return out
    }

    private func createEvent(_ a: Args) throws -> String {
        let title = try a.requiredString("title")
        let allDay = try a.bool("allDay") ?? false
        let (start, end) = try a.eventTimes(allDay: allDay, existing: nil)

        let calendar: EKCalendar
        if let id = try a.string("calendarId") {
            calendar = try writableCalendar(id)
        } else {
            guard let def = store.defaultCalendarForNewEvents else {
                throw ToolError("No default calendar is set. Pass calendarId (see calendar_list_calendars).")
            }
            calendar = def
        }

        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = title
        event.isAllDay = allDay
        event.startDate = start
        event.endDate = end
        if let v = try a.string("location") { event.location = v }
        if let v = try a.string("notes") { event.notes = v }
        if let rule = try a.recurrenceRule() { event.recurrenceRules = rule.map { [$0] } }
        if let alerts = try a.alerts() { event.alarms = alerts }

        do {
            try store.save(event, span: .thisEvent, commit: true)
        } catch {
            throw ToolError("Could not save the event: \(error.localizedDescription)")
        }
        return "Created.\n\n" + summary(event)
    }

    private func updateEvent(_ a: Args) throws -> String {
        let event = try findEvent(a)
        let span = try editSpan(a, event)
        guard event.calendar.allowsContentModifications else {
            throw ToolError("The calendar \"\(event.calendar.title)\" is read-only.")
        }

        var changed = false
        if let v = try a.string("title") { event.title = v; changed = true }
        if let v = try a.string("location") { event.location = v.isEmpty ? nil : v; changed = true }
        if let v = try a.string("notes") { event.notes = v.isEmpty ? nil : v; changed = true }

        let allDay = try a.bool("allDay")
        if allDay != nil || a.has("startDate") || a.has("endDate") {
            let isAllDay = allDay ?? event.isAllDay
            let (start, end) = try a.eventTimes(allDay: isAllDay, existing: event)
            event.isAllDay = isAllDay
            event.startDate = start
            event.endDate = end
            changed = true
        }
        if let id = try a.string("calendarId") {
            event.calendar = try writableCalendar(id)
            changed = true
        }
        if let rule = try a.recurrenceRule() {
            event.recurrenceRules = rule.map { [$0] }
            changed = true
        }
        if let alerts = try a.alerts() { event.alarms = alerts; changed = true }

        guard changed else {
            throw ToolError("Nothing to change. Pass at least one field to update.")
        }
        do {
            try store.save(event, span: span, commit: true)
        } catch {
            throw ToolError("Could not save the change: \(error.localizedDescription)")
        }
        return "Updated.\n\n" + summary(event)
    }

    private func deleteEvent(_ a: Args) throws -> String {
        let event = try findEvent(a)
        let span = try editSpan(a, event)
        guard event.calendar.allowsContentModifications else {
            throw ToolError("The calendar \"\(event.calendar.title)\" is read-only.")
        }
        // Read everything we report before removing it.
        let what = summary(event)
        let scope: String
        if !(event.hasRecurrenceRules || event.isDetached) {
            scope = ""
        } else if span == .thisEvent {
            scope = " (this occurrence only)"
        } else {
            scope = a.has("occurrenceStart") ? " (this and all later occurrences)" : " (the whole series)"
        }
        do {
            try store.remove(event, span: span, commit: true)
        } catch {
            throw ToolError("Could not delete the event: \(error.localizedDescription)")
        }
        return "Deleted\(scope):\n\n" + what
    }

    // MARK: - Finding events

    /// Looks an event up by id, and for a repeating event, by occurrence.
    ///
    /// EventKit gives every occurrence of a series the same identifier and
    /// returns the *first* occurrence for it, so without `occurrenceStart` an
    /// edit meant for next Tuesday would land on the first one ever. Upstream
    /// had exactly that bug.
    private func findEvent(_ a: Args) throws -> EKEvent {
        let id = try a.requiredString("eventId")
        guard let base = store.event(withIdentifier: id) else {
            throw ToolError("No event with id \(id). It may have been deleted; list or search again.")
        }
        guard let occurrence = try a.date("occurrenceStart") else { return base }

        let window = DateInterval(start: dates.addingDays(-1, to: occurrence.date),
                                  end: dates.addingDays(2, to: occurrence.date))
        let candidates = store.events(matching: store.predicateForEvents(
            withStart: window.start, end: window.end, calendars: [base.calendar]))
            .filter { $0.eventIdentifier == id }
        let target = occurrence.hasTime ? occurrence.date : dates.startOfDay(occurrence.date)
        func near(_ d: Date?) -> Bool { d.map { abs($0.timeIntervalSince(target)) < 60 } ?? false }

        if let hit = candidates.first(where: { near($0.occurrenceDate) }) ?? candidates.first(where: { near($0.startDate) }) {
            return hit
        }
        throw ToolError("Event \(id) has no occurrence starting \(dates.iso(target)). List events for that day to get the right occurrenceStart.")
    }

    /// For a repeating event, refuses to guess which occurrences to change.
    private func editSpan(_ a: Args, _ event: EKEvent) throws -> EKSpan {
        let repeating = event.hasRecurrenceRules || event.isDetached
        let requested = try a.string("span")?.lowercased()
        guard repeating else { return .thisEvent }

        switch requested {
        case nil:
            throw ToolError("""
                "\(event.title ?? "This event")" repeats. Say which to change: span "this" (one \
                occurrence, needs occurrenceStart), "future" (this and later ones, needs \
                occurrenceStart) or "all" (the whole series).
                """)
        case "all":
            // The first occurrence plus .futureEvents is the whole series.
            if a.has("occurrenceStart") {
                throw ToolError("For span \"all\", leave out occurrenceStart.")
            }
            return .futureEvents
        case "this", "future":
            guard a.has("occurrenceStart") else {
                throw ToolError("span \"\(requested!)\" needs occurrenceStart: the start of the occurrence, as listed.")
            }
            return requested == "this" ? .thisEvent : .futureEvents
        default:
            throw ToolError("span must be \"this\", \"future\" or \"all\".")
        }
    }

    private func writableCalendar(_ id: String) throws -> EKCalendar {
        guard let c = store.calendar(withIdentifier: id) else {
            throw ToolError("No calendar with id \(id). Use calendar_list_calendars.")
        }
        guard c.allowsContentModifications else {
            throw ToolError("The calendar \"\(c.title)\" is read-only.")
        }
        return c
    }

    private func fetch(_ range: DateInterval, _ calendars: [EKCalendar]?) -> [EKEvent] {
        store.events(matching: store.predicateForEvents(withStart: range.start, end: range.end, calendars: calendars))
            .sorted { ($0.startDate, $0.title ?? "") < ($1.startDate, $1.title ?? "") }
    }

    // MARK: - Rendering

    private func render(_ events: [EKEvent], heading: String) -> String {
        var out = "\(events.count) \(heading):\n"
        for e in events.prefix(maxResults) { out += "\n" + summary(e) }
        if events.count > maxResults {
            out += "\n(\(events.count - maxResults) more not shown. Narrow the date range or the calendars.)\n"
        }
        return out
    }

    private func summary(_ e: EKEvent) -> String {
        var out = "- \(e.title ?? "(untitled)")\n"
        out += "  when: \(dates.describe(start: e.startDate, end: e.endDate, allDay: e.isAllDay))\n"
        out += "  calendar: \(e.calendar.title)\n"
        if let loc = e.location, !loc.isEmpty { out += "  location: \(loc)\n" }
        out += "  eventId: \(e.eventIdentifier ?? "unknown")\n"
        if e.hasRecurrenceRules || e.isDetached, let occ = e.occurrenceDate {
            out += "  repeats: yes; occurrenceStart: \(dates.iso(occ))\n"
        }
        return out
    }

    private func describe(_ r: EKRecurrenceRule) -> String {
        let unit: String
        switch r.frequency {
        case .daily: unit = "day"
        case .weekly: unit = "week"
        case .monthly: unit = "month"
        case .yearly: unit = "year"
        @unknown default: unit = "period"
        }
        var s = r.interval == 1 ? "every \(unit)" : "every \(r.interval) \(unit)s"
        if let days = r.daysOfTheWeek, !days.isEmpty {
            s += " on " + days.map { Args.weekdayNames[$0.dayOfTheWeek.rawValue - 1] }.joined(separator: ", ")
        }
        if let end = r.recurrenceEnd {
            if let d = end.endDate { s += ", until \(dates.day(d))" } else { s += ", \(end.occurrenceCount) times" }
        }
        return s
    }

    private func typeName(_ t: EKCalendarType) -> String {
        switch t {
        case .local: return "On My Mac"
        case .calDAV: return "CalDAV/iCloud"
        case .exchange: return "Exchange"
        case .subscription: return "subscribed, read-only"
        case .birthday: return "birthdays"
        @unknown default: return "other"
        }
    }

    private func statusName(_ s: EKParticipantStatus) -> String {
        switch s {
        case .accepted: return "accepted"
        case .declined: return "declined"
        case .tentative: return "maybe"
        case .pending: return "no reply"
        case .delegated: return "delegated"
        case .completed: return "completed"
        case .inProcess: return "in process"
        default: return "unknown"
        }
    }
}

// MARK: - Arguments

/// Typed, validating access to a tool call's arguments. Wrong types are an
/// error, never silently ignored: upstream dropped a bad recurrence rule and
/// reported success.
struct Args {
    static let weekdayNames = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]

    let raw: [String: Any]
    let dates: DateCodec

    init(_ raw: [String: Any], _ dates: DateCodec) {
        self.raw = raw
        self.dates = dates
    }

    func has(_ key: String) -> Bool { raw[key] != nil && !(raw[key] is NSNull) }

    func string(_ key: String) throws -> String? {
        guard has(key) else { return nil }
        guard let s = raw[key] as? String else { throw ToolError("\(key) must be a string.") }
        return s
    }

    func requiredString(_ key: String) throws -> String {
        guard let s = try string(key), !s.isEmpty else { throw ToolError("\(key) is required.") }
        return s
    }

    func bool(_ key: String) throws -> Bool? {
        guard has(key) else { return nil }
        guard let n = raw[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
            throw ToolError("\(key) must be true or false.")
        }
        return n.boolValue
    }

    func int(_ key: String) throws -> Int? {
        guard has(key) else { return nil }
        guard let n = raw[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue == n.doubleValue.rounded() else {
            throw ToolError("\(key) must be a whole number.")
        }
        return n.intValue
    }

    func ints(_ key: String) throws -> [Int]? {
        guard has(key) else { return nil }
        guard let arr = raw[key] as? [Any] else { throw ToolError("\(key) must be a list of numbers.") }
        return try arr.map { v in
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else {
                throw ToolError("\(key) must be a list of whole numbers.")
            }
            return n.intValue
        }
    }

    func strings(_ key: String) throws -> [String]? {
        guard has(key) else { return nil }
        guard let arr = raw[key] as? [String] else { throw ToolError("\(key) must be a list of strings.") }
        return arr
    }

    func date(_ key: String) throws -> DateInput? {
        guard let s = try string(key) else { return nil }
        guard let d = dates.parse(s) else {
            throw ToolError("\(key) \"\(s)\" is not a date. Use YYYY-MM-DD or YYYY-MM-DD HH:MM (24-hour, local time).")
        }
        return d
    }

    /// A query range. A date-only end is inclusive: the whole of that day.
    func dateRange(startKey: String, endKey: String, required: Bool) throws -> DateInterval {
        guard let s = try date(startKey) else { throw ToolError("\(startKey) is required.") }
        let e = try date(endKey) ?? s
        let start = s.hasTime ? s.date : dates.startOfDay(s.date)
        let end = e.hasTime ? e.date : dates.addingDays(1, to: dates.startOfDay(e.date))
        guard end > start else { throw ToolError("\(endKey) is before \(startKey).") }
        // EventKit silently truncates predicates longer than four years.
        guard end.timeIntervalSince(start) <= 4 * 365 * 86_400 else {
            throw ToolError("That range is over four years, which the calendar can't search in one go. Narrow it.")
        }
        return DateInterval(start: start, end: end)
    }

    /// Start and end for a new or edited event.
    ///
    /// All-day: dates are inclusive days, so start == end is a one-day event
    /// (upstream rejected that). Timed: end defaults to one hour after start,
    /// or keeps the event's existing length when only the start moves.
    func eventTimes(allDay: Bool, existing: EKEvent?) throws -> (Date, Date) {
        let s = try date("startDate")
        let e = try date("endDate")

        if allDay {
            guard let firstInput = s ?? existing.map({ DateInput(date: $0.startDate, hasTime: false) }) else {
                throw ToolError("startDate is required.")
            }
            let first = dates.startOfDay(firstInput.date)
            let last: Date
            if let e {
                last = dates.startOfDay(e.date)
            } else if let existing, s == nil {
                last = dates.startOfDay(existing.endDate.addingTimeInterval(-1))
            } else {
                last = first
            }
            guard last >= first else { throw ToolError("endDate is before startDate.") }
            // EventKit's own convention for all-day events: the last second of the last day.
            return (first, dates.addingDays(1, to: last).addingTimeInterval(-1))
        }

        if let s, !s.hasTime {
            throw ToolError("startDate needs a time for a timed event (YYYY-MM-DD HH:MM), or set allDay to true.")
        }
        if let e, !e.hasTime {
            throw ToolError("endDate needs a time for a timed event (YYYY-MM-DD HH:MM), or set allDay to true.")
        }
        guard let start = s?.date ?? existing?.startDate else { throw ToolError("startDate is required.") }

        let end: Date
        if let e {
            end = e.date
        } else if let existing, !existing.isAllDay {
            end = s == nil ? existing.endDate : start.addingTimeInterval(existing.endDate.timeIntervalSince(existing.startDate))
        } else {
            end = start.addingTimeInterval(3600)
        }
        guard end > start else { throw ToolError("The event must end after it starts.") }
        return (start, end)
    }

    func calendars(in store: EKEventStore) throws -> [EKCalendar]? {
        var ids = try strings("calendarIds") ?? []
        if let one = try string("calendarId") { ids.append(one) }
        if ids.isEmpty { return nil }
        return try ids.map { id in
            guard let c = store.calendar(withIdentifier: id) else {
                throw ToolError("No calendar with id \(id). Use calendar_list_calendars.")
            }
            return c
        }
    }

    /// nil: leave recurrence alone. .some(nil): remove it. .some(rule): set it.
    func recurrenceRule() throws -> EKRecurrenceRule?? {
        guard let freq = try string("recurrenceFrequency")?.lowercased() else {
            for k in ["recurrenceInterval", "recurrenceEndDate", "recurrenceCount", "recurrenceWeekdays", "recurrenceDaysOfMonth"]
            where has(k) {
                throw ToolError("\(k) needs recurrenceFrequency as well.")
            }
            return nil
        }
        let frequency: EKRecurrenceFrequency
        switch freq {
        case "none": return .some(nil)
        case "daily": frequency = .daily
        case "weekly": frequency = .weekly
        case "monthly": frequency = .monthly
        case "yearly": frequency = .yearly
        default: throw ToolError("recurrenceFrequency must be daily, weekly, monthly, yearly or none.")
        }

        let interval = try int("recurrenceInterval") ?? 1
        guard interval >= 1 else { throw ToolError("recurrenceInterval must be 1 or more.") }

        var end: EKRecurrenceEnd?
        if let d = try date("recurrenceEndDate") {
            if has("recurrenceCount") { throw ToolError("Give recurrenceEndDate or recurrenceCount, not both.") }
            // Inclusive: an occurrence on the end date itself still happens.
            end = EKRecurrenceEnd(end: dates.addingDays(1, to: dates.startOfDay(d.date)).addingTimeInterval(-1))
        } else if let n = try int("recurrenceCount") {
            guard n >= 1 else { throw ToolError("recurrenceCount must be 1 or more.") }
            end = EKRecurrenceEnd(occurrenceCount: n)
        }

        let weekdays = try (strings("recurrenceWeekdays") ?? []).map { name -> EKRecurrenceDayOfWeek in
            guard let i = Self.weekdayNames.firstIndex(of: name.lowercased()),
                  let day = EKWeekday(rawValue: i + 1) else {
                throw ToolError("recurrenceWeekdays: \"\(name)\" is not a weekday name.")
            }
            return EKRecurrenceDayOfWeek(day)
        }
        let monthDays = try (ints("recurrenceDaysOfMonth") ?? []).map { d -> NSNumber in
            guard (1...31).contains(d) else { throw ToolError("recurrenceDaysOfMonth must be between 1 and 31.") }
            return NSNumber(value: d)
        }
        if !weekdays.isEmpty && frequency != .weekly {
            throw ToolError("recurrenceWeekdays only works with weekly recurrence.")
        }
        if !monthDays.isEmpty && frequency != .monthly {
            throw ToolError("recurrenceDaysOfMonth only works with monthly recurrence.")
        }

        return .some(EKRecurrenceRule(
            recurrenceWith: frequency, interval: interval,
            daysOfTheWeek: weekdays.isEmpty ? nil : weekdays,
            daysOfTheMonth: monthDays.isEmpty ? nil : monthDays,
            monthsOfTheYear: nil, weeksOfTheYear: nil, daysOfTheYear: nil, setPositions: nil,
            end: end))
    }

    /// nil: leave alerts alone. []: remove all.
    func alerts() throws -> [EKAlarm]? {
        guard let minutes = try ints("alertMinutesBefore") else { return nil }
        return try minutes.map { m in
            guard m >= 0 else { throw ToolError("alertMinutesBefore values must be 0 or more.") }
            return EKAlarm(relativeOffset: TimeInterval(-m * 60))
        }
    }
}
