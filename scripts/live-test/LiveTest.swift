// Live end-to-end test: drives the real server over stdio against a throwaway
// calendar, and checks every outcome directly in EventKit, not by trusting the
// server's own replies.
//
// Run only somewhere disposable (the test VM). It creates a calendar called
// "eventkit-mcp live test", and deletes it and everything in it at the end.
//
//   swiftc -O scripts/live-test/LiveTest.swift -o live-test
//   ./live-test /path/to/eventkit-mcp
//
// Exit status 0 means every check passed.

import EventKit
import Foundation

let calendarName = "eventkit-mcp live test"
var failures = 0
var passes = 0

func check(_ ok: Bool, _ what: String) {
    if ok { passes += 1; print("  ok    \(what)") } else { failures += 1; print("  FAIL  \(what)") }
}

func die(_ message: String) -> Never {
    print("ABORT: \(message)")
    exit(2)
}

// MARK: - EventKit side (the independent witness)

let store = EKEventStore()

func requestAccess() async -> Bool {
    if #available(macOS 14.0, *) {
        return (try? await store.requestFullAccessToEvents()) ?? false
    }
    return await withCheckedContinuation { c in store.requestAccess(to: .event) { ok, _ in c.resume(returning: ok) } }
}

func makeTestCalendar() throws -> EKCalendar {
    for old in store.calendars(for: .event) where old.title == calendarName {
        try store.removeCalendar(old, commit: true)
    }
    let cal = EKCalendar(for: .event, eventStore: store)
    cal.title = calendarName
    guard let source = store.sources.first(where: { $0.sourceType == .local })
            ?? store.defaultCalendarForNewEvents?.source else {
        die("no calendar source to create the test calendar in")
    }
    cal.source = source
    try store.saveCalendar(cal, commit: true)
    return cal
}

func events(in cal: EKCalendar, from: Date, to: Date) -> [EKEvent] {
    store.reset()
    guard let fresh = store.calendar(withIdentifier: cal.calendarIdentifier) else { return [] }
    return store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: [fresh]))
        .sorted { $0.startDate < $1.startDate }
}

// MARK: - Server side

final class Server {
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    var buffer = Data()
    var nextId = 1

    init(path: String) throws {
        process.executableURL = URL(fileURLWithPath: path)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
    }

    func request(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let id = nextId
        nextId += 1
        let msg: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        var data = try JSONSerialization.data(withJSONObject: msg)
        data.append(0x0A)
        input.fileHandleForWriting.write(data)

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<nl]
                buffer.removeSubrange(...nl)
                guard let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if obj["id"] as? Int == id { return obj }
                continue
            }
            // Wait for data with a timeout: availableData alone blocks forever
            // if the server hangs, and the deadline would never be checked.
            var pfd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 200) <= 0 {
                if !process.isRunning { die("server exited (status \(process.terminationStatus))") }
                continue
            }
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty {
                if !process.isRunning { die("server exited (status \(process.terminationStatus))") }
                usleep(20_000)
            } else {
                buffer.append(chunk)
            }
        }
        die("no reply to \(method) within 30s")
    }

    /// Calls a tool. Returns (text, isError).
    func call(_ tool: String, _ args: [String: Any]) throws -> (String, Bool) {
        let reply = try request("tools/call", ["name": tool, "arguments": args])
        guard let result = reply["result"] as? [String: Any] else {
            return ("protocol error: \(reply["error"] ?? "?")", true)
        }
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (text, result["isError"] as? Bool ?? false)
    }

    func stop() {
        input.fileHandleForWriting.closeFile()
        process.waitUntilExit()
    }
}

/// Every "eventId: X" in a reply, in order.
func eventIds(_ text: String) -> [String] {
    // Works for both formats: "  eventId: X" (full) and "... · eventId: X · ..." (compact).
    text.split(separator: "\n").compactMap { line in
        guard let r = line.range(of: "eventId: ") else { return nil }
        let rest = line[r.upperBound...]
        return String(rest.components(separatedBy: " · ")[0]).trimmingCharacters(in: .whitespaces)
    }
}

/// Every "occurrenceStart: X" in a reply, in order.
func occurrenceStarts(_ text: String) -> [String] {
    text.split(separator: "\n").compactMap { line in
        guard let r = line.range(of: "occurrenceStart: ") else { return nil }
        return String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - The run

guard CommandLine.arguments.count == 2 else {
    print("usage: live-test /path/to/eventkit-mcp")
    exit(2)
}
let serverPath = CommandLine.arguments[1]

let cal = Calendar.current
func day(_ offset: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
    let base = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: Date()))!
    return cal.date(bySettingHour: hour, minute: minute, second: 0, of: base)!
}
let fmtDay = DateFormatter()
fmtDay.dateFormat = "yyyy-MM-dd"
fmtDay.locale = Locale(identifier: "en_US_POSIX")
let fmtTime = DateFormatter()
fmtTime.dateFormat = "yyyy-MM-dd HH:mm"
fmtTime.locale = Locale(identifier: "en_US_POSIX")

guard await requestAccess() else {
    die("this test program has no calendar access (System Settings > Privacy & Security > Calendars)")
}
let testCal: EKCalendar
do { testCal = try makeTestCalendar() } catch { die("could not create the test calendar: \(error)") }
let calId = testCal.calendarIdentifier

let server: Server
do { server = try Server(path: serverPath) } catch { die("could not start \(serverPath): \(error)") }

func cleanup() {
    server.stop()
    store.reset()
    if let c = store.calendar(withIdentifier: calId) { try? store.removeCalendar(c, commit: true) }
}

do {
    print("Handshake")
    let initReply = try server.request("initialize", [
        "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "live-test", "version": "1"],
    ])
    check(initReply["result"] != nil, "initialize")

    print("Access and calendars")
    let (cals, calsErr) = try server.call("calendar_list_calendars", [:])
    check(!calsErr, "list calendars works (server has calendar access)")
    if calsErr { print("        server said: \(cals)"); cleanup(); exit(1) }
    check(cals.contains(calendarName) && cals.contains(calId), "test calendar is listed with its id")

    print("One-off timed event")
    let (created, createErr) = try server.call("calendar_create_event", [
        "title": "Lunch with Kenzie", "startDate": fmtTime.string(from: day(1, 12)), "calendarId": calId,
    ])
    check(!createErr, "create")
    let lunchId = eventIds(created).first ?? ""
    var seen = events(in: testCal, from: day(1), to: day(2))
    check(seen.count == 1 && seen.first?.title == "Lunch with Kenzie", "exists in EventKit")
    check(seen.first.map { $0.startDate == day(1, 12) && $0.endDate == day(1, 13) } ?? false, "noon to 1pm (default one hour)")

    print("One-day all-day event")
    let (_, allDayErr) = try server.call("calendar_create_event", [
        "title": "Day off", "startDate": fmtDay.string(from: day(2)), "endDate": fmtDay.string(from: day(2)),
        "allDay": true, "calendarId": calId,
    ])
    check(!allDayErr, "create with start == end")
    seen = events(in: testCal, from: day(2), to: day(3)).filter { $0.title == "Day off" }
    check(seen.count == 1 && seen.first?.isAllDay == true, "all-day, exactly one")
    check(seen.first.map { cal.isDate($0.startDate, inSameDayAs: day(2)) && $0.endDate <= day(3) } ?? false, "covers that one day only")

    print("Range includes its last day")
    let (listed, _) = try server.call("calendar_list_events", [
        "startDate": fmtDay.string(from: day(1)), "endDate": fmtDay.string(from: day(2)), "calendarIds": [calId],
    ])
    check(listed.contains("Lunch with Kenzie") && listed.contains("Day off"), "list over day 1..2 returns both")
    check(eventIds(listed).contains(lunchId), "listing carries the eventId")

    print("Weekly series: 4 occurrences from day 7, 09:00")
    let (series, seriesErr) = try server.call("calendar_create_event", [
        "title": "Yoga", "startDate": fmtTime.string(from: day(7, 9)), "calendarId": calId,
        "recurrenceFrequency": "weekly", "recurrenceCount": 4,
    ])
    check(!seriesErr, "create")
    let yogaId = eventIds(series).first ?? ""
    let range = (day(6), day(7 + 28))
    seen = events(in: testCal, from: range.0, to: range.1).filter { $0.title == "Yoga" }
    check(seen.count == 4, "4 occurrences in EventKit (got \(seen.count))")

    let (yogaList, _) = try server.call("calendar_list_events", [
        "startDate": fmtDay.string(from: range.0), "endDate": fmtDay.string(from: range.1), "calendarIds": [calId],
    ])
    let occ = occurrenceStarts(yogaList)
    check(occ.count == 4, "listing shows 4 occurrenceStart values (got \(occ.count))")

    print("Refuses to guess on a repeating event")
    let (_, noSpanErr) = try server.call("calendar_update_event", ["eventId": yogaId, "title": "Hot yoga"])
    check(noSpanErr, "update without span is an error")
    seen = events(in: testCal, from: range.0, to: range.1)
    check(seen.filter { $0.title == "Hot yoga" }.isEmpty, "and changed nothing")

    print("Move only the 2nd occurrence an hour later (the upstream bug)")
    if occ.count == 4 {
        let (_, moveErr) = try server.call("calendar_update_event", [
            "eventId": yogaId, "occurrenceStart": occ[1], "span": "this",
            "startDate": fmtTime.string(from: day(14, 10)),
        ])
        check(!moveErr, "update span this")
        let hours = events(in: testCal, from: range.0, to: range.1).filter { $0.title == "Yoga" }
            .map { cal.component(.hour, from: $0.startDate) }
        check(hours == [9, 10, 9, 9], "only the 2nd moved: hours \(hours), want [9, 10, 9, 9]")
    }

    print("Cancel from the 3rd occurrence on")
    if occ.count == 4 {
        let (_, cutErr) = try server.call("calendar_delete_event", [
            "eventId": yogaId, "occurrenceStart": occ[2], "span": "future",
        ])
        check(!cutErr, "delete span future")
        let left = events(in: testCal, from: range.0, to: range.1).filter { $0.title == "Yoga" }
        check(left.count == 2, "2 occurrences left (got \(left.count))")
        check(left.allSatisfy { $0.startDate < day(21) }, "the remaining ones are the first two")
    }

    print("Search")
    let (found, _) = try server.call("calendar_search_events", ["query": "kenzie", "calendarIds": [calId]])
    check(found.contains("Lunch with Kenzie") && !found.contains("Yoga"), "case-insensitive match, nothing else")

    print("Delete the one-off")
    let (_, delErr) = try server.call("calendar_delete_event", ["eventId": lunchId])
    check(!delErr, "delete")
    check(events(in: testCal, from: day(1), to: day(2)).filter { $0.title == "Lunch with Kenzie" }.isEmpty, "gone from EventKit")

    print("Details include notes, alerts and the repeat rule")
    let (detailed, detailedErr) = try server.call("calendar_create_event", [
        "title": "Piano lesson", "startDate": fmtTime.string(from: day(4, 16)), "calendarId": calId,
        "notes": "Bring the Chopin book", "alertMinutesBefore": [30],
        "recurrenceFrequency": "weekly", "recurrenceCount": 2,
    ])
    check(!detailedErr, "create with notes, an alert and a repeat")
    let (details, _) = try server.call("calendar_get_event", ["eventId": eventIds(detailed).first ?? ""])
    check(details.contains("notes: Bring the Chopin book"), "notes are shown")
    check(details.contains("alerts: 30 min before"), "the alert is shown")
    check(details.contains("repeat rule: every week, 2 times"), "the repeat rule has its own label")
    check(details.components(separatedBy: "repeats:").count == 2, "and 'repeats:' appears once")

    print("Google-style HTML notes come back as plain text")
    let html = "<p>Join the call:<br><a href=\"https://example.com/j/123\">https://example.com/j/123</a></p><p>Agenda &amp; notes: <b>Q1 plans</b></p><ul><li>Budget</li><li>Hiring</li></ul>"
    let (htmlMade, _) = try server.call("calendar_create_event", [
        "title": "Planning sync", "startDate": fmtTime.string(from: day(4, 11)), "calendarId": calId, "notes": html,
    ])
    let (htmlDetails, _) = try server.call("calendar_get_event", ["eventId": eventIds(htmlMade).first ?? ""])
    check(htmlDetails.contains("Agenda & notes: Q1 plans") && htmlDetails.contains("- Budget")
          && htmlDetails.contains("https://example.com/j/123"), "readable text, link kept")
    check(!htmlDetails.contains("<p>") && !htmlDetails.contains("&amp;") && !htmlDetails.contains("<b>"), "no tags or entities left")
    let (htmlFound, _) = try server.call("calendar_search_events", ["query": "agenda & notes", "calendarIds": [calId]])
    check(htmlFound.contains("Planning sync"), "search matches the plain text, not the HTML")
    let stored = events(in: testCal, from: day(4), to: day(5)).first { $0.title == "Planning sync" }
    check(stored?.notes == html, "the stored notes are untouched")

    print("Lists are compact and limited")
    for i in 0..<120 {
        let e = EKEvent(eventStore: store)
        e.calendar = testCal
        e.title = "Filler \(i)"
        e.startDate = day(50 + i % 30, 8 + i % 10)
        e.endDate = e.startDate.addingTimeInterval(1800)
        e.notes = String(repeating: "Long notes stay out of listings. ", count: 20)
        try store.save(e, span: .thisEvent, commit: false)
    }
    try store.commit()
    let (bulk, _) = try server.call("calendar_list_events", [
        "startDate": fmtDay.string(from: day(50)), "endDate": fmtDay.string(from: day(80)), "calendarIds": [calId],
    ])
    let bulkLines = bulk.split(separator: "\n").filter { $0.contains(" Filler ") }
    check(bulkLines.count == 100, "default limit: 100 shown (got \(bulkLines.count))")
    check(bulk.contains("20 more not shown"), "and it says how many more there are")
    check(bulkLines.allSatisfy { $0.contains("eventId: ") && $0.contains(":") && $0.hasPrefix("- ") },
          "one line per event: time, title and eventId together")
    check(!bulk.contains("\n  when: "), "not the long format")
    check(bulk.utf8.count < 100 * 180, "compact: under 180 bytes an event (\(bulk.utf8.count / 100))")
    check(!bulk.contains("Long notes"), "notes stay out of listings")
    check(eventIds(bulk).count == 100, "every line carries its eventId")
    let (all120, _) = try server.call("calendar_list_events", [
        "startDate": fmtDay.string(from: day(50)), "endDate": fmtDay.string(from: day(80)), "calendarIds": [calId], "limit": 200,
    ])
    check(all120.split(separator: "\n").filter { $0.contains(" Filler ") }.count == 120, "limit raises it")
    let (full3, _) = try server.call("calendar_list_events", [
        "startDate": fmtDay.string(from: day(50)), "calendarIds": [calId], "format": "full", "limit": 3,
    ])
    check(full3.contains("  when: ") && full3.contains("  calendar: "), "format full still gives the long form")
    let (_, badLimitErr) = try server.call("calendar_list_events", ["startDate": fmtDay.string(from: day(50)), "limit": 0])
    check(badLimitErr, "limit 0 is refused")

    print("Every reply names the time zone it uses")
    check(created.hasPrefix("Times are in "), "reply starts with the zone: \(created.prefix(50))")

    print("A huge alert value is refused, and the server survives it")
    let (_, hugeErr) = try server.call("calendar_create_event", [
        "title": "x", "startDate": fmtTime.string(from: day(3, 9)), "calendarId": calId,
        "alertMinutesBefore": [200000000000000000],
    ])
    check(hugeErr, "refused")
    let (_, aliveErr) = try server.call("calendar_list_calendars", [:])
    check(!aliveErr, "the server still answers")

    print("An occurrence moved days away in Calendar.app can still be edited")
    let (club, clubErr) = try server.call("calendar_create_event", [
        "title": "Book club", "startDate": fmtTime.string(from: day(8, 19)), "calendarId": calId,
        "recurrenceFrequency": "weekly", "recurrenceCount": 3,
    ])
    check(!clubErr, "create a 3-week series")
    let clubId = eventIds(club).first ?? ""
    if let second = events(in: testCal, from: day(15), to: day(16)).first(where: { $0.title == "Book club" }) {
        // What dragging it in Calendar.app does: same series, new day.
        second.startDate = day(18, 19)
        second.endDate = day(18, 20)
        try store.save(second, span: .thisEvent, commit: true)
    }
    // What Claude does: list the day, then use the eventId and occurrenceStart it
    // shows. On a local calendar a moved occurrence reports its new start as its
    // occurrence date (measured 2026-12-18); other sources may keep the original
    // slot, which the server's wide lookup also handles.
    let (day18, _) = try server.call("calendar_list_events", ["startDate": fmtDay.string(from: day(18)), "calendarIds": [calId]])
    let listedId = eventIds(day18).first ?? ""
    let listedOcc = occurrenceStarts(day18).first ?? ""
    check(day18.contains("Book club") && !listedOcc.isEmpty, "the listing shows it on day 18, as a repeating occurrence")
    let (getMsg, getErr) = try server.call("calendar_get_event", ["eventId": listedId, "occurrenceStart": listedOcc])
    check(!getErr && getMsg.contains("Book club"), "found from the listing's eventId and occurrenceStart")
    let (movedMsg, movedErr) = try server.call("calendar_delete_event", [
        "eventId": listedId, "occurrenceStart": listedOcc, "span": "this",
    ])
    check(!movedErr, "deleted the same way")
    if movedErr { print("        server said: \(movedMsg)") }
    let clubs = events(in: testCal, from: day(7), to: day(30)).filter { $0.title == "Book club" }
    check(clubs.count == 2 && !clubs.contains { cal.isDate($0.startDate, inSameDayAs: day(18)) },
          "only the moved one is gone (\(clubs.count) left)")

    print("Moving a 3-day all-day event keeps all 3 days")
    let (conf, confErr) = try server.call("calendar_create_event", [
        "title": "Conference", "allDay": true, "calendarId": calId,
        "startDate": fmtDay.string(from: day(10)), "endDate": fmtDay.string(from: day(12)),
    ])
    check(!confErr, "create")
    let confId = eventIds(conf).first ?? ""
    let (_, confMoveErr) = try server.call("calendar_update_event", ["eventId": confId, "startDate": fmtDay.string(from: day(20))])
    check(!confMoveErr, "move the start only")
    let moved = events(in: testCal, from: day(19), to: day(25)).filter { $0.title == "Conference" }
    check(moved.count == 1 && cal.isDate(moved[0].startDate, inSameDayAs: day(20))
          && cal.isDate(moved[0].endDate.addingTimeInterval(-1), inSameDayAs: day(22)), "now day 20 to day 22")
    let (toTimedMsg, toTimedErr) = try server.call("calendar_update_event", ["eventId": confId, "allDay": false])
    check(toTimedErr && toTimedMsg.contains("give startDate"), "making it timed without a time is refused")

    print("span all with a new time: every occurrence, past ones included, keeps its date")
    let (standup, standupErr) = try server.call("calendar_create_event", [
        "title": "Standup", "startDate": fmtTime.string(from: day(-2, 9)), "calendarId": calId,
        "recurrenceFrequency": "daily", "recurrenceCount": 5,
    ])
    check(!standupErr, "create 5 days, starting 2 days ago")
    let standupId = eventIds(standup).first ?? ""
    let (_, allErr) = try server.call("calendar_update_event", [
        "eventId": standupId, "span": "all", "startDate": fmtTime.string(from: day(1, 9, 30)),
    ])
    check(!allErr, "update span all, startDate taken from an upcoming occurrence")
    var ups = events(in: testCal, from: day(-3), to: day(4)).filter { $0.title == "Standup" }
    check(ups.count == 5 && cal.isDate(ups[0].startDate, inSameDayAs: day(-2)), "all 5 still there, first one 2 days ago (\(ups.count))")
    check(ups.allSatisfy { cal.component(.hour, from: $0.startDate) == 9 && cal.component(.minute, from: $0.startDate) == 30 },
          "all at 09:30")

    print("span all with occurrenceStart: the whole series shifts by the same amount")
    let (_, shiftErr) = try server.call("calendar_update_event", [
        "eventId": standupId, "span": "all", "occurrenceStart": fmtTime.string(from: day(1, 9, 30)),
        "startDate": fmtTime.string(from: day(1, 11, 30)),
    ])
    check(!shiftErr, "update")
    ups = events(in: testCal, from: day(-3), to: day(4)).filter { $0.title == "Standup" }
    check(ups.count == 5 && cal.isDate(ups[0].startDate, inSameDayAs: day(-2))
          && ups.allSatisfy { cal.component(.hour, from: $0.startDate) == 11 }, "all 5 at 11:30, first one unchanged")

    print("A weekly pattern starts on one of its own days")
    let names = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    let gymDay = names[cal.component(.weekday, from: day(31)) - 1]
    let (gymMsg, gymErr) = try server.call("calendar_create_event", [
        "title": "Gym", "startDate": fmtTime.string(from: day(30, 18)), "calendarId": calId,
        "recurrenceFrequency": "weekly", "recurrenceWeekdays": [gymDay], "recurrenceCount": 2,
    ])
    check(!gymErr && gymMsg.contains("moved the start"), "created, and says it moved the start")
    let gyms = events(in: testCal, from: day(29), to: day(45)).filter { $0.title == "Gym" }
    check(gyms.count == 2 && cal.isDate(gyms[0].startDate, inSameDayAs: day(31)), "2 sessions, the first on day 31, not day 30")

    print("Times in another place's zone: noon Milwaukee time")
    var chicago = Calendar(identifier: .gregorian)
    chicago.timeZone = TimeZone(identifier: "America/Chicago")!
    let lunchDay = chicago.dateComponents([.year, .month, .day], from: day(5, 12))
    let noonThere = chicago.date(from: DateComponents(year: lunchDay.year, month: lunchDay.month, day: lunchDay.day, hour: 12))!
    let dayText = String(format: "%04d-%02d-%02d", lunchDay.year!, lunchDay.month!, lunchDay.day!)
    let (tzMsg, tzErr) = try server.call("calendar_create_event", [
        "title": "Lunch with Oona", "startDate": "\(dayText) 12:00", "timeZone": "America/Chicago", "calendarId": calId,
    ])
    check(!tzErr, "create with timeZone")
    let oona = events(in: testCal, from: day(3), to: day(8)).filter { $0.title == "Lunch with Oona" }
    check(oona.count == 1 && oona[0].startDate == noonThere, "starts at 12:00 Chicago time")
    check(oona.first?.timeZone?.identifier == "America/Chicago", "and keeps the Chicago zone")
    if TimeZone.current.identifier != "America/Chicago" {
        check(tzMsg.contains("in its own time zone (America/Chicago"), "the reply shows it in Chicago time too")
    }

    print("Search with only an end date")
    let (endOnly, endOnlyErr) = try server.call("calendar_search_events", [
        "query": "conference", "endDate": fmtDay.string(from: day(40)), "calendarIds": [calId],
    ])
    check(!endOnlyErr && endOnly.contains("Conference"), "searches the year before it, and finds the conference")

    print("Travelling: the Mac's time zone changes while Claude is running")
    // As on a trip: the server keeps running and the system zone changes.
    // Needs passwordless sudo, which the disposable test VM has.
    func setZone(_ id: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/usr/sbin/systemsetup", "-settimezone", id]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit() } catch { return false }
        return p.terminationStatus == 0
    }
    let originalZone = TimeZone.current.identifier
    if setZone("America/New_York") {
        // macOS announces a zone change asynchronously. Wait (up to 10 s) until
        // the server's replies name the new zone; a server that never re-reads
        // it times out here and fails below, which is the point.
        var seenNewZone = false
        for _ in 0..<20 {
            let (probe, _) = try server.call("calendar_list_events", ["startDate": fmtDay.string(from: day(6)), "calendarIds": [calId]])
            if probe.contains("America/New_York") { seenNewZone = true; break }
            usleep(500_000)
        }
        check(seenNewZone, "the server notices the new zone within 10 seconds")
        let (tripMsg, tripErr) = try server.call("calendar_create_event", [
            "title": "Hotel check-in", "startDate": "\(fmtDay.string(from: day(6))) 15:00", "calendarId": calId,
        ])
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = TimeZone(identifier: "America/New_York")!
        let ymd = cal.dateComponents([.year, .month, .day], from: day(6, 12))
        let threeThere = ny.date(from: DateComponents(year: ymd.year, month: ymd.month, day: ymd.day, hour: 15))!
        let hotel = events(in: testCal, from: day(5), to: day(8)).filter { $0.title == "Hotel check-in" }
        check(!tripErr && tripMsg.contains("America/New_York"), "the reply names the new zone")
        check(hotel.count == 1 && hotel[0].startDate == threeThere, "15:00 means 15:00 in the new zone, without a restart")
        _ = setZone(originalZone)
    } else {
        check(false, "could not change the VM's time zone (sudo -n systemsetup)")
    }

    print("Bad input is an error, not silently ignored")
    let (_, badErr) = try server.call("calendar_create_event", [
        "title": "x", "startDate": fmtTime.string(from: day(3, 9)), "calendarId": calId, "recurrenceFrequency": "fortnightly",
    ])
    check(badErr, "unknown recurrence frequency rejected")
    check(events(in: testCal, from: day(3), to: day(4)).isEmpty, "and nothing was created")
} catch {
    print("ABORT: \(error)")
    failures += 1
}

cleanup()
print("\n\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
