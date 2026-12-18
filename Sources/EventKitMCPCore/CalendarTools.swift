import EventKit
import Foundation

/// The calendar tools, backed by EventKit.
///
/// Scope is deliberately small: calendars and events only. No reminders, no
/// contacts, and no way to add attendees or send invitations. One caveat: when
/// an event *already* has other attendees, changing or deleting it may make the
/// calendar service (iCloud, Google, Exchange) notify them. The tool
/// descriptions tell Claude to confirm first in that case.
public final class CalendarTools: ToolProvider {
    private let store = EKEventStore()
    private let pinnedTimeZone: TimeZone?
    /// Rebuilt at the start of every call, so a trip across time zones is
    /// picked up without restarting Claude.
    private var dates: DateCodec
    /// Lists and searches return at most this many events unless `limit` says
    /// otherwise; more would only fill Claude's context.
    static let defaultLimit = 100
    static let maxLimit = 500

    /// timeZone: pin the zone (for tests). nil: follow the Mac's own zone,
    /// re-read on every call, which is also what Calendar.app shows.
    public init(timeZone: TimeZone? = nil) {
        pinnedTimeZone = timeZone
        dates = DateCodec(timeZone: timeZone ?? .current)
    }

    // MARK: - Dispatch

    public func call(_ name: String, arguments a: [String: Any]) async throws -> String {
        guard Self.toolNames.contains(name) else { throw ToolLookupError.unknownTool(name) }
        try await ensureAccess()
        // Drop cached objects so edits made in Calendar.app since the last call
        // are visible. Nothing is held across calls, so this is safe.
        store.reset()
        dates = DateCodec(timeZone: currentTimeZone())

        // Listing and searching can show another zone ("my schedule in
        // Milwaukee time"); dates given to them are read in that zone too.
        if name == "calendar_list_events" || name == "calendar_search_events",
           let tz = try Args(a, dates).timeZone("timeZone") {
            dates = DateCodec(timeZone: tz)
        }

        let args = Args(a, dates)
        let text: String
        switch name {
        case "calendar_list_calendars": return listCalendars()
        case "calendar_list_events": text = try listEvents(args)
        case "calendar_search_events": text = try searchEvents(args)
        case "calendar_get_event": text = try getEvent(args)
        case "calendar_create_event": text = try createEvent(args)
        case "calendar_update_event": text = try updateEvent(args)
        case "calendar_delete_event": text = try deleteEvent(args)
        default: throw ToolLookupError.unknownTool(name)
        }
        return "Times are in \(dates.zoneName) unless marked otherwise.\n\n" + text
    }

    private func currentTimeZone() -> TimeZone {
        if let pinnedTimeZone { return pinnedTimeZone }
        // Foundation caches the system zone for the life of the process, and
        // this one lives as long as Claude does.
        NSTimeZone.resetSystemTimeZone()
        return TimeZone.current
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

    // MARK: - Reading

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
        guard let range = try a.dateRange(startKey: "startDate", endKey: "endDate") else {
            throw ToolError("startDate is required.")
        }
        let events = fetch(range, try a.calendars(in: store))
        if events.isEmpty {
            return "No events between \(dates.day(range.start)) and \(dates.day(range.end.addingTimeInterval(-1)))."
        }
        return try render(events, heading: "event(s)", a)
    }

    private func searchEvents(_ a: Args) throws -> String {
        let query = try a.requiredString("query").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw ToolError("query cannot be empty.") }

        // Default: a year either side of today. With only an end date: the
        // year up to it.
        let today = dates.startOfDay(Date())
        let range = try a.dateRange(startKey: "startDate", endKey: "endDate", startDefaultDaysBeforeEnd: 365)
            ?? DateInterval(start: dates.addingDays(-365, to: today), end: dates.addingDays(366, to: today))

        let needle = query.lowercased()
        let matches = fetch(range, try a.calendars(in: store)).filter { e in
            [e.title, e.location, e.notes.map(HTMLText.plain)].contains { ($0 ?? "").lowercased().contains(needle) }
        }
        if matches.isEmpty {
            return "No events matching \"\(query)\" between \(dates.day(range.start)) and \(dates.day(range.end.addingTimeInterval(-1)))."
        }
        return try render(matches, heading: "event(s) matching \"\(query)\"", a)
    }

    private func getEvent(_ a: Args) throws -> String {
        let found = try findEvent(a)
        let event = found.occurrence ?? found.base
        var out = summary(event)
        // Shown as plain text: Google invites put HTML in notes. Notes are the
        // event's own content, so they can include things like meeting passwords.
        if let notes = event.notes.map(HTMLText.plain), !notes.isEmpty {
            out += "  notes: " + notes.replacingOccurrences(of: "\n", with: "\n    ") + "\n"
        }
        if let url = event.url { out += "  url: \(url.absoluteString)\n" }
        if let rules = event.recurrenceRules, !rules.isEmpty {
            out += "  repeat rule: \(rules.map(describe).joined(separator: "; "))\n"
        }
        if let alarms = event.alarms, !alarms.isEmpty {
            let parts = alarms.map { alarm -> String in
                if let d = alarm.absoluteDate { return "at \(dates.iso(d))" }
                let minutes = Int((abs(alarm.relativeOffset) / 60).rounded())
                return alarm.relativeOffset > 0 ? "\(minutes) min after the start" : "\(minutes) min before"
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

    // MARK: - Writing

    private func createEvent(_ a: Args) throws -> String {
        let title = try a.requiredString("title")
        let allDay = try a.bool("allDay") ?? false
        let zones = try a.eventZones(allDay: allDay)
        var (start, end) = try a.eventTimes(allDay: allDay, existing: nil, zones: zones)

        let calendar: EKCalendar
        if let id = try a.string("calendarId") {
            calendar = try writableCalendar(id)
        } else {
            guard let def = store.defaultCalendarForNewEvents else {
                throw ToolError("No default calendar is set. Pass calendarId (see calendar_list_calendars).")
            }
            calendar = def
        }

        // A weekly pattern on set weekdays should start on one of them, or the
        // start date itself shows up as an extra, unwanted occurrence.
        var note = ""
        let rule = try a.recurrenceRule()
        if let r = rule ?? nil, let days = r.daysOfTheWeek, !days.isEmpty {
            let cal = (zones.start ?? dates).calendar
            let wanted = Set(days.map { $0.dayOfTheWeek.rawValue })
            var shift = 0
            while !wanted.contains(cal.component(.weekday, from: cal.date(byAdding: .day, value: shift, to: start)!)) {
                shift += 1
            }
            if shift > 0 {
                start = cal.date(byAdding: .day, value: shift, to: start)!
                end = cal.date(byAdding: .day, value: shift, to: end)!
                note = "Note: moved the start to \(dates.day(start)) (\(dates.weekday(start))), the first day in the repeat pattern.\n\n"
            }
        }

        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = title
        event.isAllDay = allDay
        event.startDate = start
        event.endDate = end
        if let tz = zones.start?.timeZone { event.timeZone = tz }
        if let v = try a.string("location") { event.location = v }
        if let v = try a.string("notes") { event.notes = v }
        if let rule { event.recurrenceRules = rule.map { [$0] } }
        if let alerts = try a.alerts() { event.alarms = alerts }

        do {
            try store.save(event, span: .thisEvent, commit: true)
        } catch {
            throw ToolError("Could not save the event: \(error.localizedDescription)")
        }
        return note + "Created.\n\n" + summary(event)
    }

    private func updateEvent(_ a: Args) throws -> String {
        let found = try findEvent(a)
        let scope = try editScope(a, found)
        // The whole series lives on its first occurrence; anything narrower
        // is edited through the occurrence it starts from.
        let event = scope == .all ? found.base : (found.occurrence ?? found.base)
        guard event.calendar.allowsContentModifications else {
            throw ToolError("The calendar \"\(event.calendar.title)\" is read-only.")
        }

        var changed = false
        var note = ""
        if let v = try a.string("title") { event.title = v; changed = true }
        if let v = try a.string("location") { event.location = v.isEmpty ? nil : v; changed = true }
        if let v = try a.string("notes") { event.notes = v.isEmpty ? nil : v; changed = true }

        let allDay = try a.bool("allDay")
        if allDay != nil || a.has("startDate") || a.has("endDate") {
            let isAllDay = allDay ?? event.isAllDay
            let zones = try a.eventZones(allDay: isAllDay)
            let times: (Date, Date)
            if scope == .all && isAllDay == event.isAllDay {
                (times, note) = try a.seriesTimes(base: event, reference: found.occurrence, zones: zones)
            } else {
                times = try a.eventTimes(allDay: isAllDay, existing: event, zones: zones)
            }
            event.isAllDay = isAllDay
            event.startDate = times.0
            event.endDate = times.1
            if let tz = zones.start?.timeZone { event.timeZone = tz }
            changed = true
        } else if a.has("timeZone") || a.has("endTimeZone") {
            throw ToolError("timeZone says how to read startDate and endDate, so give at least one of them as well.")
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
            try store.save(event, span: scope.span, commit: true)
        } catch {
            throw ToolError("Could not save the change: \(error.localizedDescription)")
        }
        return note + "Updated\(scope.label).\n\n" + summary(event)
    }

    private func deleteEvent(_ a: Args) throws -> String {
        let found = try findEvent(a)
        let scope = try editScope(a, found)
        let event = scope == .all ? found.base : (found.occurrence ?? found.base)
        guard event.calendar.allowsContentModifications else {
            throw ToolError("The calendar \"\(event.calendar.title)\" is read-only.")
        }
        // Read everything we report before removing it.
        let what = summary(event)
        do {
            try store.remove(event, span: scope.span, commit: true)
        } catch {
            throw ToolError("Could not delete the event: \(error.localizedDescription)")
        }
        return "Deleted\(scope.label):\n\n" + what
    }

    // MARK: - Finding events

    private struct Found {
        /// What EventKit returns for the id: for a series, its first occurrence.
        let base: EKEvent
        /// The occurrence named by occurrenceStart, if one was given.
        let occurrence: EKEvent?

        var repeating: Bool {
            base.hasRecurrenceRules || base.isDetached || (occurrence?.isDetached ?? false)
        }
    }

    /// Looks an event up by id, and for a repeating event, by occurrence.
    ///
    /// EventKit gives every occurrence of a series the same identifier and
    /// returns the *first* occurrence for it, so without `occurrenceStart` an
    /// edit meant for next Tuesday would land on the first one ever. Upstream
    /// had exactly that bug.
    private func findEvent(_ a: Args) throws -> Found {
        let id = try a.requiredString("eventId")
        // Google calendars give an occurrence that was changed on its own an id
        // ending in "/RID=<n>". If that id doesn't resolve, fall back to the
        // series' id, and let occurrenceStart pick the occurrence. Untested
        // against a real Google account so far: no test account yet.
        let seriesId = id.range(of: "/RID=").map { String(id[..<$0.lowerBound]) }
        guard let base = store.event(withIdentifier: id) ?? seriesId.flatMap({ store.event(withIdentifier: $0) }) else {
            throw ToolError("No event with id \(id). It may have been deleted; list or search again.")
        }
        guard let occurrence = try a.date("occurrenceStart") else { return Found(base: base, occurrence: nil) }
        let target = occurrence.hasTime ? occurrence.date : dates.startOfDay(occurrence.date)

        // occurrenceStart is the occurrence's original slot, which is what the
        // listings show. An occurrence moved in Calendar.app keeps that slot
        // but can start days away from it, so search wide and match the slot.
        let window = DateInterval(start: dates.addingDays(-35, to: target), end: dates.addingDays(36, to: target))
        // A moved ("detached") occurrence can get its own eventIdentifier, but
        // it keeps the series' external identifier. Measured 2026-12-18.
        let series = base.calendarItemExternalIdentifier
        let candidates = store.events(matching: store.predicateForEvents(
            withStart: window.start, end: window.end, calendars: [base.calendar]))
            .filter { $0.eventIdentifier == id || (series != nil && $0.calendarItemExternalIdentifier == series) }
        func near(_ d: Date?) -> Bool { d.map { abs($0.timeIntervalSince(target)) < 60 } ?? false }

        if let hit = candidates.first(where: { near($0.occurrenceDate) }) ?? candidates.first(where: { near($0.startDate) }) {
            return Found(base: base, occurrence: hit)
        }
        throw ToolError("Event \(id) has no occurrence starting \(dates.iso(target)). List events for that day to get the right occurrenceStart.")
    }

    enum Scope {
        case single, this, future, all

        var span: EKSpan { self == .future || self == .all ? .futureEvents : .thisEvent }
        var label: String {
            switch self {
            case .single: return ""
            case .this: return " (this occurrence only)"
            case .future: return " (this and all later occurrences)"
            case .all: return " (every occurrence, past ones included)"
            }
        }
    }

    /// For a repeating event, refuses to guess which occurrences to change.
    private func editScope(_ a: Args, _ found: Found) throws -> Scope {
        let requested = try a.string("span")?.lowercased()
        guard found.repeating else { return .single }

        switch requested {
        case nil:
            throw ToolError("""
                "\(found.base.title ?? "This event")" repeats. Say which to change: span "this" (one \
                occurrence, needs occurrenceStart), "future" (this and later ones, needs \
                occurrenceStart) or "all" (the whole series).
                """)
        case "all":
            return .all
        case "this", "future":
            guard found.occurrence != nil else {
                throw ToolError("span \"\(requested!)\" needs occurrenceStart: the start of the occurrence, as listed.")
            }
            return requested == "this" ? .this : .future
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

    /// Compact by default: one line per event, which is all Claude needs to
    /// answer "what's on Tuesday" or to pick an eventId; get_event has the rest.
    /// A two-month list of a busy Google calendar came to ~62 KB in full form.
    private func render(_ events: [EKEvent], heading: String, _ a: Args) throws -> String {
        let limit = try a.int("limit") ?? Self.defaultLimit
        guard (1...Self.maxLimit).contains(limit) else { throw ToolError("limit must be between 1 and \(Self.maxLimit).") }
        let format = try a.string("format")?.lowercased() ?? "compact"
        guard format == "compact" || format == "full" else { throw ToolError("format must be \"compact\" or \"full\".") }

        var out = "\(events.count) \(heading):\n"
        if format == "full" {
            for e in events.prefix(limit) { out += "\n" + summary(e) }
        } else {
            out += "\n"
            for e in events.prefix(limit) { out += compactLine(e) + "\n" }
        }
        if events.count > limit {
            out += "\n(\(events.count - limit) more not shown. Narrow the dates or calendars, or raise limit, up to \(Self.maxLimit).)\n"
        }
        return out
    }

    /// `- Tue 2026-12-22 14:00–15:00 Dentist (Dale) · Personal · @ Main St · eventId: X · occurrenceStart: Y`
    private func compactLine(_ e: EKEvent) -> String {
        var line = "- "
        if e.isAllDay {
            line += dates.describe(start: e.startDate, end: e.endDate, allDay: true)
        } else {
            let sameDay = dates.calendar.isDate(e.startDate, inSameDayAs: e.endDate)
            line += "\(dates.weekday(e.startDate)) \(dates.day(e.startDate)) \(dates.hm(e.startDate))–"
            line += sameDay ? dates.hm(e.endDate) : "\(dates.weekday(e.endDate)) \(dates.day(e.endDate)) \(dates.hm(e.endDate))"
            if let tz = e.timeZone, tz.identifier != dates.timeZone.identifier {
                let there = DateCodec(timeZone: tz)
                line += " (\(there.hm(e.startDate)) \(tz.identifier))"
            }
        }
        line += " \(e.title ?? "(untitled)") · \(e.calendar.title)"
        if let loc = e.location, !loc.isEmpty { line += " · @ \(loc.count > 60 ? String(loc.prefix(57)) + "..." : loc)" }
        line += " · eventId: \(e.eventIdentifier ?? "unknown")"
        if e.hasRecurrenceRules || e.isDetached, let occ = e.occurrenceDate { line += " · occurrenceStart: \(dates.iso(occ))" }
        return line
    }

    private func summary(_ e: EKEvent) -> String {
        var out = "- \(e.title ?? "(untitled)")\n"
        out += "  when: \(dates.describe(start: e.startDate, end: e.endDate, allDay: e.isAllDay))\n"
        // An event pinned to another zone (lunch "at noon Milwaukee time") is
        // also shown in that zone, so nobody has to convert.
        if !e.isAllDay, let tz = e.timeZone, tz.identifier != dates.timeZone.identifier {
            let there = DateCodec(timeZone: tz)
            out += "  in its own time zone (\(there.zoneName)): \(there.describe(start: e.startDate, end: e.endDate, allDay: false))\n"
        }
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
        if let days = r.daysOfTheMonth, !days.isEmpty {
            s += " on day " + days.map { "\($0)" }.joined(separator: ", ")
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
    /// 90 days. Longer alerts are a mistake, and unbounded ones can overflow.
    static let maxAlertMinutes = 129_600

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

    private static func wholeNumber(_ v: Any) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue == n.doubleValue.rounded(), abs(n.doubleValue) < 1e15 else { return nil }
        return n.intValue
    }

    func int(_ key: String) throws -> Int? {
        guard has(key) else { return nil }
        guard let n = Self.wholeNumber(raw[key]!) else { throw ToolError("\(key) must be a whole number.") }
        return n
    }

    func ints(_ key: String) throws -> [Int]? {
        guard has(key) else { return nil }
        guard let arr = raw[key] as? [Any] else { throw ToolError("\(key) must be a list of numbers.") }
        return try arr.map { v in
            guard let n = Self.wholeNumber(v) else { throw ToolError("\(key) must be a list of whole numbers.") }
            return n
        }
    }

    func strings(_ key: String) throws -> [String]? {
        guard has(key) else { return nil }
        guard let arr = raw[key] as? [String] else { throw ToolError("\(key) must be a list of strings.") }
        return arr
    }

    /// A time zone by region name, such as America/Chicago. Abbreviations
    /// like CST are refused: several zones share them, and they ignore DST.
    func timeZone(_ key: String) throws -> TimeZone? {
        guard let s = try string(key)?.trimmingCharacters(in: .whitespaces) else { return nil }
        if ["utc", "gmt"].contains(s.lowercased()) { return TimeZone(identifier: "UTC") }
        if let id = TimeZone.knownTimeZoneIdentifiers.first(where: { $0.caseInsensitiveCompare(s) == .orderedSame }),
           let tz = TimeZone(identifier: id) {
            return tz
        }
        throw ToolError("\(key) \"\(s)\" is not a time zone. Use a region name such as America/Chicago or Europe/Berlin.")
    }

    func date(_ key: String, in codec: DateCodec? = nil) throws -> DateInput? {
        guard let s = try string(key) else { return nil }
        let codec = codec ?? dates
        guard let d = codec.parse(s) else {
            throw ToolError("\(key) \"\(s)\" is not a date. Use YYYY-MM-DD or YYYY-MM-DD HH:MM (24-hour, in \(codec.zoneName)).")
        }
        return d
    }

    /// A query range, or nil when neither end is given. A date-only end is
    /// inclusive: the whole of that day. With only an end, the start is
    /// `startDefaultDaysBeforeEnd` days before it, if that is allowed.
    func dateRange(startKey: String, endKey: String, startDefaultDaysBeforeEnd: Int? = nil) throws -> DateInterval? {
        let s = try date(startKey)
        let e = try date(endKey)
        if s == nil && e == nil { return nil }

        let end: Date
        if let e = e ?? s {
            end = e.hasTime ? e.date : dates.addingDays(1, to: dates.startOfDay(e.date))
        } else { return nil }
        let start: Date
        if let s {
            start = s.hasTime ? s.date : dates.startOfDay(s.date)
        } else if let days = startDefaultDaysBeforeEnd {
            start = dates.addingDays(-days, to: dates.startOfDay(end))
        } else {
            throw ToolError("\(startKey) is required.")
        }
        guard end > start else { throw ToolError("\(endKey) is before \(startKey).") }
        // EventKit silently truncates predicates longer than four years.
        guard end.timeIntervalSince(start) <= 4 * 365 * 86_400 else {
            throw ToolError("That range is over four years, which the calendar can't search in one go. Narrow it.")
        }
        return DateInterval(start: start, end: end)
    }

    /// The zones startDate and endDate are read in. nil means local time, and
    /// endTimeZone defaults to timeZone ("2 to 3pm Chicago time").
    struct Zones {
        let start: DateCodec?
        let end: DateCodec?
    }

    func eventZones(allDay: Bool) throws -> Zones {
        let start = try timeZone("timeZone").map { DateCodec(timeZone: $0) }
        let end = try timeZone("endTimeZone").map { DateCodec(timeZone: $0) } ?? start
        if allDay && (start != nil || end != nil) {
            throw ToolError("All-day events have no time zone: they cover the same dates everywhere. Leave out timeZone.")
        }
        return Zones(start: start, end: end)
    }

    /// Start and end for a new or edited event.
    ///
    /// All-day: dates are inclusive days, so start == end is a one-day event
    /// (upstream rejected that). Timed: end defaults to one hour after start,
    /// or keeps the event's existing length when only the start moves. Moving
    /// only the start of a multi-day all-day event keeps its number of days.
    func eventTimes(allDay: Bool, existing: EKEvent?, zones: Zones = Zones(start: nil, end: nil)) throws -> (Date, Date) {
        let s = try date("startDate", in: zones.start)
        let e = try date("endDate", in: zones.end)

        if allDay {
            guard let firstInput = s ?? existing.map({ DateInput(date: $0.startDate, hasTime: false) }) else {
                throw ToolError("startDate is required.")
            }
            let first = dates.startOfDay(firstInput.date)
            let last: Date
            if let e {
                last = dates.startOfDay(e.date)
            } else if let existing, existing.isAllDay {
                let oldFirst = dates.startOfDay(existing.startDate)
                let oldLast = dates.startOfDay(existing.endDate.addingTimeInterval(-1))
                let days = dates.calendar.dateComponents([.day], from: oldFirst, to: oldLast).day ?? 0
                last = dates.addingDays(max(days, 0), to: first)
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
        if let existing, existing.isAllDay, s == nil {
            throw ToolError("To turn an all-day event into a timed one, give startDate with a time.")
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

    /// New times for a whole series (span "all"), which EventKit stores on its
    /// first occurrence. Taking startDate literally there would move the
    /// series' start and erase every occurrence before it, so:
    ///
    /// - with occurrenceStart, the change is a shift from that occurrence,
    ///   applied to the whole series ("move them all a day later");
    /// - without it, only the time of day changes, on every occurrence
    ///   ("all my standups are at 9:30 now").
    func seriesTimes(base: EKEvent, reference: EKEvent?, zones: Zones) throws -> ((Date, Date), String) {
        let s = try date("startDate", in: zones.start)
        let e = try date("endDate", in: zones.end)
        let length: TimeInterval = base.endDate.timeIntervalSince(base.startDate)

        if let reference {
            var start: Date = base.startDate
            var end: Date = base.endDate
            if base.isAllDay {
                let cal = dates.calendar
                if let s {
                    let shift = cal.dateComponents([.day], from: dates.startOfDay(reference.startDate), to: dates.startOfDay(s.date)).day ?? 0
                    start = dates.addingDays(shift, to: start)
                    end = dates.addingDays(shift, to: end)
                }
                if let e {
                    let refLast = dates.startOfDay(reference.endDate.addingTimeInterval(-1))
                    let extra = cal.dateComponents([.day], from: refLast, to: dates.startOfDay(e.date)).day ?? 0
                    end = dates.addingDays(extra, to: end)
                }
            } else {
                if let s { start = base.startDate.addingTimeInterval(s.date.timeIntervalSince(reference.startDate)) }
                switch (s, e) {
                case let (s?, e?): end = start.addingTimeInterval(e.date.timeIntervalSince(s.date))
                case let (nil, e?): end = base.endDate.addingTimeInterval(e.date.timeIntervalSince(reference.endDate))
                default: end = start.addingTimeInterval(length)
                }
            }
            guard end > start else { throw ToolError("The event must end after it starts.") }
            if !dates.calendar.isDate(start, inSameDayAs: base.startDate), let rule = base.recurrenceRules?.first,
               !(rule.daysOfTheWeek ?? []).isEmpty || !(rule.daysOfTheMonth ?? []).isEmpty {
                throw ToolError("""
                    This series repeats on set days, so moving it to other days means changing the \
                    pattern: pass recurrenceFrequency with new recurrenceWeekdays or recurrenceDaysOfMonth.
                    """)
            }
            return ((start, end), "")
        }

        if base.isAllDay {
            throw ToolError("""
                To move an all-day series to other days, pass occurrenceStart for the occurrence \
                you are moving, and the series moves by the same amount.
                """)
        }
        // Time of day only, on the series' own first date.
        func sameDay(as day: Date, at input: DateInput, _ codec: DateCodec?) -> Date {
            let cal = (codec ?? dates).calendar
            let t = cal.dateComponents([.hour, .minute, .second], from: input.date)
            return cal.date(bySettingHour: t.hour ?? 0, minute: t.minute ?? 0, second: t.second ?? 0, of: day) ?? day
        }
        let start: Date = s.map { sameDay(as: base.startDate, at: $0, zones.start) } ?? base.startDate
        var end: Date
        if let e, let s {
            end = start.addingTimeInterval(e.date.timeIntervalSince(s.date))
        } else if let e {
            end = sameDay(as: base.endDate, at: e, zones.end)
        } else {
            end = start.addingTimeInterval(length)
        }
        if end <= start { end = dates.addingDays(1, to: end) }
        return ((start, end), "Note: only the time of day was changed, on every occurrence. To move the whole series to other days, pass occurrenceStart for the occurrence you are moving.\n\n")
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
            guard (0...Self.maxAlertMinutes).contains(m) else {
                throw ToolError("alertMinutesBefore values must be between 0 and \(Self.maxAlertMinutes) (90 days).")
            }
            return EKAlarm(relativeOffset: -Double(m) * 60)
        }
    }
}
