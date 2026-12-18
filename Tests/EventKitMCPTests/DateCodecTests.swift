import XCTest
@testable import EventKitMCPCore

final class DateCodecTests: XCTestCase {
    // Fixed zone so the tests don't depend on the machine running them.
    let codec = DateCodec(timeZone: TimeZone(identifier: "America/Los_Angeles")!)

    func testDateOnlyIsLocalMidnightWithoutTime() throws {
        let d = try XCTUnwrap(codec.parse("2026-12-17"))
        XCTAssertFalse(d.hasTime)
        XCTAssertEqual(codec.iso(d.date), "2026-12-17T00:00:00-08:00")
    }

    func testAcceptsSpaceAndTSeparatorsWithOptionalSeconds() throws {
        for s in ["2026-12-17 14:30", "2026-12-17T14:30", "2026-12-17 14:30:00", "2026-12-17T14:30:00"] {
            let d = try XCTUnwrap(codec.parse(s), s)
            XCTAssertTrue(d.hasTime, s)
            XCTAssertEqual(codec.iso(d.date), "2026-12-17T14:30:00-08:00", s)
        }
    }

    func testExplicitOffsetIsHonoured() throws {
        let d = try XCTUnwrap(codec.parse("2026-12-17T14:30:00Z"))
        XCTAssertEqual(codec.iso(d.date), "2026-12-17T06:30:00-08:00")
        let berlin = try XCTUnwrap(codec.parse("2026-12-17T14:30:00+01:00"))
        XCTAssertEqual(codec.iso(berlin.date), "2026-12-17T05:30:00-08:00")
    }

    func testOwnOutputParsesBack() throws {
        let d = try XCTUnwrap(codec.parse("2026-07-04 09:15"))
        XCTAssertEqual(try XCTUnwrap(codec.parse(codec.iso(d.date))).date, d.date)
    }

    func testRejectsJunkAndImpossibleDates() {
        for s in ["", "tomorrow", "12/17/2026", "2026-13-01", "2026-02-30", "2026-12-17 25:00"] {
            XCTAssertNil(codec.parse(s), s)
        }
    }

    func testDescribeShowsWeekdays() throws {
        let start = try XCTUnwrap(codec.parse("2026-12-17 14:00")).date
        let end = try XCTUnwrap(codec.parse("2026-12-17 15:00")).date
        XCTAssertEqual(codec.describe(start: start, end: end, allDay: false),
                       "2026-12-17T14:00:00-08:00 (Thu) to 2026-12-17T15:00:00-08:00")
    }

    func testAllDayEndConventionsReadAsTheSameLastDay() throws {
        let day = try XCTUnwrap(codec.parse("2026-12-25")).date
        let lastSecond = codec.addingDays(1, to: day).addingTimeInterval(-1)
        let nextMidnight = codec.addingDays(1, to: day)
        XCTAssertEqual(codec.describe(start: day, end: lastSecond, allDay: true), "2026-12-25 (Fri), all day")
        XCTAssertEqual(codec.describe(start: day, end: nextMidnight, allDay: true), "2026-12-25 (Fri), all day")

        let threeDays = codec.addingDays(3, to: day).addingTimeInterval(-1)
        XCTAssertEqual(codec.describe(start: day, end: threeDays, allDay: true),
                       "2026-12-25 (Fri) to 2026-12-27 (Sun), all day")
    }

    func testDSTDayIsTwentyThreeHours() throws {
        // 2027-03-14 is spring-forward in Los Angeles. Day arithmetic must use
        // the calendar, not 86,400 seconds, or ranges drift by an hour.
        let day = try XCTUnwrap(codec.parse("2027-03-14")).date
        let next = codec.addingDays(1, to: day)
        XCTAssertEqual(next.timeIntervalSince(day), 23 * 3600)
        XCTAssertEqual(codec.iso(next), "2027-03-15T00:00:00-07:00")
    }
}

final class ArgsTests: XCTestCase {
    let codec = DateCodec(timeZone: TimeZone(identifier: "America/Los_Angeles")!)

    private func args(_ json: String) throws -> Args {
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return Args(obj, codec)
    }

    private func assertToolError<T>(_ block: @autoclosure () throws -> T, contains text: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try block(), file: file, line: line) { error in
            let message = (error as? ToolError)?.message ?? "\(error)"
            XCTAssertTrue(message.contains(text), "\"\(message)\" lacks \"\(text)\"", file: file, line: line)
        }
    }

    func testDateOnlyRangeIncludesTheWholeEndDay() throws {
        // Upstream bug: a range ending 12-19 stopped at 12-19 00:00 and dropped that day.
        let r = try args(#"{"startDate":"2026-12-17","endDate":"2026-12-19"}"#)
            .dateRange(startKey: "startDate", endKey: "endDate")!
        XCTAssertEqual(codec.iso(r.start), "2026-12-17T00:00:00-08:00")
        XCTAssertEqual(codec.iso(r.end), "2026-12-20T00:00:00-08:00")
    }

    func testSingleDateRangeIsThatDay() throws {
        let r = try args(#"{"startDate":"2026-12-17"}"#)
            .dateRange(startKey: "startDate", endKey: "endDate")!
        XCTAssertEqual(r.duration, 24 * 3600)
    }

    func testRangeValidation() throws {
        assertToolError(try args(#"{"startDate":"2026-12-17","endDate":"2026-12-01"}"#)
            .dateRange(startKey: "startDate", endKey: "endDate"), contains: "before")
        assertToolError(try args(#"{"startDate":"2020-01-01","endDate":"2026-01-01"}"#)
            .dateRange(startKey: "startDate", endKey: "endDate"), contains: "four years")
        assertToolError(try args(#"{"startDate":"next tuesday"}"#)
            .dateRange(startKey: "startDate", endKey: "endDate"), contains: "not a date")
    }

    func testOneDayAllDayEventIsAllowed() throws {
        // Upstream rejected start == end for all-day events.
        let (start, end) = try args(#"{"startDate":"2026-12-25","endDate":"2026-12-25"}"#)
            .eventTimes(allDay: true, existing: nil)
        XCTAssertEqual(codec.iso(start), "2026-12-25T00:00:00-08:00")
        XCTAssertEqual(codec.iso(end), "2026-12-25T23:59:59-08:00")
    }

    func testTimedEventDefaultsToOneHour() throws {
        let (start, end) = try args(#"{"startDate":"2026-12-17 14:00"}"#).eventTimes(allDay: false, existing: nil)
        XCTAssertEqual(end.timeIntervalSince(start), 3600)
    }

    func testTimedEventNeedsTimes() throws {
        assertToolError(try args(#"{"startDate":"2026-12-17"}"#).eventTimes(allDay: false, existing: nil),
                        contains: "needs a time")
        assertToolError(try args(#"{"startDate":"2026-12-17 14:00","endDate":"2026-12-17 13:00"}"#)
            .eventTimes(allDay: false, existing: nil), contains: "end after")
    }

    func testWrongTypesAreErrorsNotIgnored() throws {
        assertToolError(try args(#"{"allDay":"yes"}"#).bool("allDay"), contains: "true or false")
        assertToolError(try args(#"{"recurrenceInterval":true}"#).int("recurrenceInterval"), contains: "whole number")
        assertToolError(try args(#"{"recurrenceInterval":1.5}"#).int("recurrenceInterval"), contains: "whole number")
        assertToolError(try args(#"{"title":5}"#).string("title"), contains: "string")
    }

    func testBadRecurrenceIsAnError() throws {
        // Upstream silently created a one-off event for an unknown frequency.
        assertToolError(try args(#"{"recurrenceFrequency":"fortnightly"}"#).recurrenceRule(), contains: "must be")
        assertToolError(try args(#"{"recurrenceFrequency":"weekly","recurrenceWeekdays":["funday"]}"#).recurrenceRule(),
                        contains: "not a weekday")
        assertToolError(try args(#"{"recurrenceFrequency":"daily","recurrenceWeekdays":["monday"]}"#).recurrenceRule(),
                        contains: "only works with weekly")
        assertToolError(try args(#"{"recurrenceCount":3}"#).recurrenceRule(), contains: "needs recurrenceFrequency")
        assertToolError(try args(#"{"recurrenceFrequency":"weekly","recurrenceCount":3,"recurrenceEndDate":"2027-01-01"}"#)
            .recurrenceRule(), contains: "not both")
    }

    func testRecurrenceRuleShapes() throws {
        let none = try args(#"{"recurrenceFrequency":"none"}"#).recurrenceRule()
        // A change was requested, and the change is "remove repetition".
        guard case .some(.none) = none else { return XCTFail("expected .some(nil), got \(String(describing: none))") }
        // No recurrence fields at all: no change requested.
        let untouched = try args("{}").recurrenceRule()
        XCTAssertTrue(untouched == nil)

        let weekly = try XCTUnwrap(try args(#"{"recurrenceFrequency":"weekly","recurrenceInterval":2,"recurrenceWeekdays":["monday","Thursday"],"recurrenceCount":10}"#).recurrenceRule() ?? nil)
        XCTAssertEqual(weekly.frequency, .weekly)
        XCTAssertEqual(weekly.interval, 2)
        XCTAssertEqual(weekly.daysOfTheWeek?.map { $0.dayOfTheWeek }, [.monday, .thursday])
        XCTAssertEqual(weekly.recurrenceEnd?.occurrenceCount, 10)
    }

    func testAlerts() throws {
        XCTAssertNil(try args("{}").alerts())
        XCTAssertEqual(try args(#"{"alertMinutesBefore":[]}"#).alerts()?.count, 0)
        XCTAssertEqual(try args(#"{"alertMinutesBefore":[30,0]}"#).alerts()?.map(\.relativeOffset), [-1800, 0])
        assertToolError(try args(#"{"alertMinutesBefore":[-5]}"#).alerts(), contains: "between 0 and")
    }

    func testAlertsAreBoundedAndNeverOverflow() throws {
        // A huge value used to overflow Int and crash the whole server.
        XCTAssertEqual(try args(#"{"alertMinutesBefore":[129600]}"#).alerts()?.first?.relativeOffset, -129_600 * 60)
        assertToolError(try args(#"{"alertMinutesBefore":[129601]}"#).alerts(), contains: "90 days")
        assertToolError(try args(#"{"alertMinutesBefore":[200000000000000000]}"#).alerts(), contains: "whole numbers")
        assertToolError(try args(#"{"alertMinutesBefore":[7.5]}"#).alerts(), contains: "whole numbers")
    }

    func testSearchRangeWithOnlyAnEnd() throws {
        let a = try args(#"{"endDate":"2027-03-01"}"#)
        assertToolError(try a.dateRange(startKey: "startDate", endKey: "endDate"), contains: "startDate is required")
        let r = try XCTUnwrap(try a.dateRange(startKey: "startDate", endKey: "endDate", startDefaultDaysBeforeEnd: 365))
        XCTAssertEqual(codec.iso(r.end), "2027-03-02T00:00:00-08:00")
        XCTAssertEqual(codec.day(r.start), "2026-03-02")
        XCTAssertNil(try args("{}").dateRange(startKey: "startDate", endKey: "endDate"))
    }

    func testTimeZonesByRegionName() throws {
        XCTAssertEqual(try args(#"{"timeZone":"america/chicago"}"#).timeZone("timeZone")?.identifier, "America/Chicago")
        XCTAssertEqual(try args(#"{"timeZone":"UTC"}"#).timeZone("timeZone")?.secondsFromGMT(), 0)
        assertToolError(try args(#"{"timeZone":"CST"}"#).timeZone("timeZone"), contains: "region name")
        assertToolError(try args(#"{"timeZone":"Milwaukee"}"#).timeZone("timeZone"), contains: "region name")
        assertToolError(try args(#"{"timeZone":"America/Chicago","startDate":"2026-12-25"}"#).eventZones(allDay: true),
                        contains: "no time zone")
    }

    func testTimesInAnotherZoneConvertAcrossDaylightSaving() throws {
        // Noon Milwaukee time, before and after the US change on 2027-03-14,
        // read while the Mac is in Los Angeles: 10:00 both times, because
        // both zones change together.
        for (day, utc) in [("2026-12-23", "18:00"), ("2027-03-16", "17:00")] {
            let a = try args(#"{"timeZone":"America/Chicago","startDate":"\#(day) 12:00"}"#)
            let (start, end) = try a.eventTimes(allDay: false, existing: nil, zones: a.eventZones(allDay: false))
            let utcCodec = DateCodec(timeZone: TimeZone(identifier: "UTC")!)
            XCTAssertEqual(utcCodec.iso(start), "\(day)T\(utc):00+00:00")
            XCTAssertEqual(codec.iso(start), "\(day)T10:00:00" + (day < "2027-03-14" ? "-08:00" : "-07:00"))
            XCTAssertEqual(end.timeIntervalSince(start), 3600)
        }
    }

    func testTravelWithDifferentStartAndEndZones() throws {
        // Leave Seattle at noon, arrive at 7pm Central: five hours door to door.
        let a = try args(#"{"startDate":"2026-12-28 12:00","timeZone":"America/Los_Angeles","endDate":"2026-12-28 19:00","endTimeZone":"America/Chicago"}"#)
        let (start, end) = try a.eventTimes(allDay: false, existing: nil, zones: a.eventZones(allDay: false))
        XCTAssertEqual(end.timeIntervalSince(start), 5 * 3600)
    }

    func testDateErrorsNameTheZone() throws {
        assertToolError(try args(#"{"startDate":"soon"}"#).date("startDate"), contains: "America/Los_Angeles")
    }
}
