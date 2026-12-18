import Foundation

extension CalendarTools {
    static let toolNames: Set<String> = Set(definitionList.compactMap { $0["name"] as? String })

    public var definitions: [[String: Any]] { Self.definitionList }

    private static func prop(_ type: String, _ description: String) -> [String: Any] {
        ["type": type, "description": description]
    }

    private static let listing: [String: Any] = [
        "limit": ["type": "integer", "minimum": 1, "maximum": CalendarTools.maxLimit,
                  "description": "Most events to return. Default \(CalendarTools.defaultLimit)."],
        "format": ["type": "string", "enum": ["compact", "full"],
                   "description": "compact (default): one line per event with its eventId. full: several lines each. For one event's notes, alerts and attendees, use calendar_get_event."],
    ]

    private static let dateHelp = "YYYY-MM-DD, or YYYY-MM-DD HH:MM (24-hour). Read as the Mac's local time unless timeZone is given."

    private static let eventId = prop("string", "The eventId from a list, search or get result.")
    private static let occurrenceStart = prop("string",
        "For a repeating event: the occurrenceStart shown for the occurrence you mean. Leave out for one-off events.")
    private static let span = [
        "type": "string", "enum": ["this", "future", "all"],
        "description": "Required for a repeating event. this: only this occurrence (needs occurrenceStart). future: this and every later one (needs occurrenceStart). all: every occurrence, past ones included. With all, a new startDate changes only the time of day; to move the whole series to other days, also pass occurrenceStart for the occurrence being moved, and every occurrence shifts by the same amount.",
    ] as [String: Any]

    private static let fieldProps: [String: Any] = [
        "title": prop("string", "Event title."),
        "startDate": prop("string", "Start. \(dateHelp) A date alone only with allDay."),
        "endDate": prop("string", "End. \(dateHelp) For all-day events this is the last day, inclusive. Timed events default to one hour."),
        "allDay": prop("boolean", "All-day event."),
        "location": prop("string", "Location. An empty string clears it."),
        "notes": prop("string", "Notes. An empty string clears them."),
        "calendarId": prop("string", "Calendar id from calendar_list_calendars."),
        "alertMinutesBefore": ["type": "array", "items": ["type": "integer", "minimum": 0, "maximum": Args.maxAlertMinutes],
                               "description": "Alerts, in minutes before the start, up to 90 days (129600). [] removes all."],
        "timeZone": prop("string", "Region name, such as America/Chicago, for when the user gives times in another place's time (\"noon Milwaukee time\"). startDate and endDate are read in it, daylight saving included, and the event keeps that zone. Not for all-day events."),
        "endTimeZone": prop("string", "Region name for endDate when it differs from the start, such as a flight from America/Los_Angeles to America/Chicago. Defaults to timeZone."),
        "recurrenceFrequency": ["type": "string", "enum": ["daily", "weekly", "monthly", "yearly", "none"],
                                "description": "Makes the event repeat. none removes repetition."],
        "recurrenceInterval": ["type": "integer", "minimum": 1, "description": "Repeat every N periods. Default 1."],
        "recurrenceWeekdays": ["type": "array",
                               "items": ["type": "string", "enum": ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]],
                               "description": "Weekly only: which days. If startDate isn't one of them, the start moves forward to the first one that is."],
        "recurrenceDaysOfMonth": ["type": "array", "items": ["type": "integer", "minimum": 1, "maximum": 31],
                                  "description": "Monthly only: which days of the month."],
        "recurrenceEndDate": prop("string", "Last day the series can occur (YYYY-MM-DD, inclusive)."),
        "recurrenceCount": ["type": "integer", "minimum": 1, "description": "Number of occurrences. Instead of recurrenceEndDate."],
    ]

    private static func schema(_ props: [String: Any], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": props, "required": required, "additionalProperties": false]
    }

    private static func annotations(readOnly: Bool, destructive: Bool = false, idempotent: Bool = false) -> [String: Any] {
        ["readOnlyHint": readOnly, "destructiveHint": destructive, "idempotentHint": idempotent, "openWorldHint": false]
    }

    static let definitionList: [[String: Any]] = [
        [
            "name": "calendar_list_calendars",
            "title": "List calendars",
            "description": "Lists every calendar with its id, account, and whether it can be changed.",
            "inputSchema": schema([:]),
            "annotations": annotations(readOnly: true, idempotent: true),
        ],
        [
            "name": "calendar_list_events",
            "title": "List events",
            "description": "Lists events in a date range, across all calendars or the ones given. Times are shown with the weekday, in the Mac's local time or in timeZone if given. Each event's eventId (and occurrenceStart, for repeating events) is what the other tools take.",
            "inputSchema": schema([
                "startDate": prop("string", "First day or moment. \(dateHelp)"),
                "endDate": prop("string", "Last day (inclusive) or moment. Defaults to startDate, so one date lists that whole day."),
                "calendarIds": ["type": "array", "items": ["type": "string"], "description": "Only these calendars."],
                "timeZone": prop("string", "Show times in this zone (region name, such as America/Chicago), and read startDate and endDate in it. Default: the Mac's."),
            ].merging(listing) { a, _ in a }, required: ["startDate"]),
            "annotations": annotations(readOnly: true, idempotent: true),
        ],
        [
            "name": "calendar_search_events",
            "title": "Search events",
            "description": "Finds events whose title, location or notes contain the text (case-insensitive). Searches a year either side of today unless a range is given; with only endDate, the year before it.",
            "inputSchema": schema([
                "query": prop("string", "Text to look for."),
                "startDate": prop("string", "Optional range start. \(dateHelp)"),
                "endDate": prop("string", "Optional range end, inclusive."),
                "calendarIds": ["type": "array", "items": ["type": "string"], "description": "Only these calendars."],
                "timeZone": prop("string", "Show times in this zone (region name). Default: the Mac's."),
            ].merging(listing) { a, _ in a }, required: ["query"]),
            "annotations": annotations(readOnly: true, idempotent: true),
        ],
        [
            "name": "calendar_get_event",
            "title": "Get event details",
            "description": "Full details of one event: notes (as plain text, even when the invite used HTML), repetition, alerts, attendees.",
            "inputSchema": schema(["eventId": eventId, "occurrenceStart": occurrenceStart], required: ["eventId"]),
            "annotations": annotations(readOnly: true, idempotent: true),
        ],
        [
            "name": "calendar_create_event",
            "title": "Create event",
            "description": "Creates an event, in the default calendar unless calendarId is given. Does not invite anyone.",
            "inputSchema": schema(fieldProps, required: ["title", "startDate"]),
            "annotations": annotations(readOnly: false),
        ],
        [
            "name": "calendar_update_event",
            "title": "Update event",
            "description": "Changes the fields given and leaves the rest alone. Moving only startDate keeps the event's length, in days for an all-day event. For a repeating event, span is required, and occurrenceStart too unless span is all. If the event has other attendees, the calendar service may send them an update, so confirm with the user first.",
            "inputSchema": schema(fieldProps.merging([
                "eventId": eventId, "occurrenceStart": occurrenceStart, "span": span,
            ]) { a, _ in a }, required: ["eventId"]),
            "annotations": annotations(readOnly: false, destructive: true, idempotent: true),
        ],
        [
            "name": "calendar_delete_event",
            "title": "Delete event",
            "description": "Deletes an event. For a repeating event, span is required, and occurrenceStart too unless span is all. Before deleting more than one event or occurrence, or a repeating series from a date on (span future or all), list exactly what would be deleted and ask the user to confirm, and delete nothing until they do. That holds even when the request itself was broad, such as \"clear my week\". A single event or occurrence the user names can be deleted without asking, unless it has other attendees: the calendar service may notify them, so confirm first.",
            "inputSchema": schema(["eventId": eventId, "occurrenceStart": occurrenceStart, "span": span], required: ["eventId"]),
            "annotations": annotations(readOnly: false, destructive: true),
        ],
    ]
}
