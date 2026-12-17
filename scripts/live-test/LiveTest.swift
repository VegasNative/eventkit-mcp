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
    text.split(separator: "\n").compactMap { line in
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("eventId: ") ? String(t.dropFirst("eventId: ".count)) : nil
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
        "title": "Lunch with Pat", "startDate": fmtTime.string(from: day(1, 12)), "calendarId": calId,
    ])
    check(!createErr, "create")
    let lunchId = eventIds(created).first ?? ""
    var seen = events(in: testCal, from: day(1), to: day(2))
    check(seen.count == 1 && seen.first?.title == "Lunch with Pat", "exists in EventKit")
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
    check(listed.contains("Lunch with Pat") && listed.contains("Day off"), "list over day 1..2 returns both")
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
    let (found, _) = try server.call("calendar_search_events", ["query": "pat", "calendarIds": [calId]])
    check(found.contains("Lunch with Pat") && !found.contains("Yoga"), "case-insensitive match, nothing else")

    print("Delete the one-off")
    let (_, delErr) = try server.call("calendar_delete_event", ["eventId": lunchId])
    check(!delErr, "delete")
    check(events(in: testCal, from: day(1), to: day(2)).filter { $0.title == "Lunch with Pat" }.isEmpty, "gone from EventKit")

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
