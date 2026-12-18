import Foundation

/// A date the model sent us, and whether it carried a time of day.
public struct DateInput: Equatable {
    public let date: Date
    public let hasTime: Bool
}

/// Parses and formats dates in one time zone (the Mac's, by default).
///
/// Input is lenient: `2026-12-17`, `2026-12-17 14:30`, `2026-12-17T14:30`,
/// with optional seconds, or full ISO 8601 with an offset. Output is always
/// ISO 8601 with the local offset plus the weekday, because models are bad at
/// working out weekdays themselves and ambiguous local times cause wrong edits.
public struct DateCodec {
    public let timeZone: TimeZone
    public let calendar: Calendar

    public init(timeZone: TimeZone = .current) {
        self.timeZone = timeZone
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        self.calendar = cal
    }

    private func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = timeZone
        f.dateFormat = format
        f.isLenient = false
        return f
    }

    public func parse(_ raw: String) -> DateInput? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // Explicit offset or Z: honour it exactly.
        for options: ISO8601DateFormatter.Options in [
            [.withInternetDateTime],
            [.withInternetDateTime, .withFractionalSeconds],
        ] {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = options
            if let d = iso.date(from: s) { return DateInput(date: d, hasTime: true) }
        }

        for format in [
            "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
        ] {
            if let d = formatter(format).date(from: s) { return DateInput(date: d, hasTime: true) }
        }
        if let d = formatter("yyyy-MM-dd").date(from: s) {
            return DateInput(date: d, hasTime: false)
        }
        return nil
    }

    public func startOfDay(_ d: Date) -> Date { calendar.startOfDay(for: d) }

    public func addingDays(_ n: Int, to d: Date) -> Date {
        calendar.date(byAdding: .day, value: n, to: d) ?? d.addingTimeInterval(Double(n) * 86_400)
    }

    public func iso(_ d: Date) -> String {
        formatter("yyyy-MM-dd'T'HH:mm:ssxxx").string(from: d)
    }

    public func day(_ d: Date) -> String {
        formatter("yyyy-MM-dd").string(from: d)
    }

    /// "America/Chicago (UTC-06:00)": the region name plus today's offset.
    public var zoneName: String {
        "\(timeZone.identifier) (UTC\(formatter("xxx").string(from: Date())))"
    }

    /// "14:30": time of day, 24-hour.
    public func hm(_ d: Date) -> String {
        formatter("HH:mm").string(from: d)
    }

    public func weekday(_ d: Date) -> String {
        formatter("EEE").string(from: d)
    }

    /// One line describing when something happens.
    public func describe(start: Date, end: Date, allDay: Bool) -> String {
        if allDay {
            // EventKit reports an all-day event's end as the last second of its
            // last day (or, from some sources, midnight after it). Step back a
            // second so both read as the same last day.
            let last = end.addingTimeInterval(-1) < start ? start : end.addingTimeInterval(-1)
            if calendar.isDate(start, inSameDayAs: last) {
                return "\(day(start)) (\(weekday(start))), all day"
            }
            return "\(day(start)) (\(weekday(start))) to \(day(last)) (\(weekday(last))), all day"
        }
        return "\(iso(start)) (\(weekday(start))) to \(iso(end))"
    }
}
