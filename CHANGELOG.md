# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [2.2.0] - 2026-12-18

### Added
- **Time zones.** `timeZone` and `endTimeZone` on create and update read the times in another
  place's zone ("noon Milwaukee time", or a flight from Seattle to Central time), with daylight
  saving handled by macOS. The event keeps that zone, and listings show it in both. List and
  search take `timeZone` to show a schedule in another zone. Every reply names the zone it uses.
- Four prompt-test scenarios: lunch in another zone, travel across zones, a date after the next
  daylight-saving change, and "all my standups are at 9:30 now".

### Fixed
Found by an independent code review on 2026-12-18.
- `span: "all"` with a new startDate moved the start of the whole series, which erased every
  earlier occurrence. Now it changes only the time of day. With `occurrenceStart`, the whole
  series shifts by the same amount instead.
- An occurrence moved more than about a day in Calendar.app could not be edited or deleted. The
  lookup now searches five weeks either side and matches the occurrence's original slot.
- Moving only the start of a multi-day all-day event cut it to one day. It now keeps its length.
- A huge `alertMinutesBefore` overflowed and crashed the server. Alerts are now limited to 90
  days. Fractional numbers in lists are refused instead of being cut down.
- The server read the Mac's time zone once at launch, so after travelling every new event was off
  by the difference until Claude restarted. It now re-reads the zone on every call.
- Editing an event with other attendees can make the calendar service notify them. The update
  tool now tells Claude to confirm first, as delete already did, and the README says so.
- A weekly series on set weekdays that started on another day got an extra first occurrence. The
  start now moves forward to the first matching day, and the reply says so.
- Smaller fixes:
  - Search with only an end date errored; it now searches the year before it.
  - Making an all-day event timed without giving a time quietly made it midnight to 1am; now
    it's an error.
  - An alert set after the start showed as "-15 min before".
  - Batch and other non-object JSON-RPC messages got the wrong error code (2025-03-26, the one
    protocol version that requires batches, is no longer offered), and non-object `arguments`
    are refused.
- The manifest and description now say Apple silicon only.
- Test tooling:
  - The prompt-test fixture refuses to run outside the test VM, because seeding deletes every
    writable calendar.
  - The `shift` scenario no longer fails on weekends.
  - The live test's timeout now works when the server hangs.
  - A broken sandbox check now fails with a message.

### Changed
- Test fixtures and README examples use names from *Oona Out of Order* (Oona, Madeleine, Dale,
  Kenzie).
- The changelog's links point at this repository.

## [2.1.1] - 2026-12-17

### Changed
- `calendar_delete_event` now tells Claude to list what it would delete and get a confirmation
  before deleting more than one event or occurrence, or a series from a date on, even when the
  request was broad ("clear my week"). Deleting a single named event is unchanged. Found by the
  new prompt test: 2.1.0 cleared a week of six events without asking.

### Added
- `scripts/prompt-test.sh`: Claude Code in a disposable VM handles seven plain-language requests
  against a seeded calendar, and the outcomes are checked in EventKit. First run 2026-12-17 on
  2.1.0 with Sonnet 5.5: reading, moving, skipping one occurrence, adding, changing a series from
  a date, and cancelling were all correct. "Clear my calendar for the week of ..." deleted that
  week's six occurrences (correctly scoped) without asking first. Fixed in 2.1.1.
- `scripts/lib/vm.sh`: VM setup shared by both VM tests.

## [2.1.0] - 2026-12-17

### Changed
- The release binary runs in the App Sandbox with only the calendars entitlement, so macOS itself
  blocks network and file access. `scripts/verify-sandbox.sh` checks this, and packaging runs it.
- Apple silicon only. The Intel build was dropped because it could not be tested.
- README: install from the GitHub release page, a section on updating, and a release checklist.

### Added
- `scripts/vm-test.sh` and `scripts/live-test/`: a live end-to-end test in a disposable headless
  Tart VM. 2.1.0 passes all 26 checks on macOS 26.6.2.

## [2.0.0] - 2026-12-17

Fork of alexchambers/calendar-mcp at 615a8e7, reviewed and reworked.

### Fixed
- `calendar_list_events` now returns each event's id, so listed events can be edited.
- Date-only ranges include the whole end day (a range ending 12-19 used to stop at 12-19 00:00).
- One-day all-day events can be created (start == end was rejected).
- Editing or deleting one occurrence of a repeating event no longer hits the first occurrence of the series.
  Repeating events now require an explicit `span` (this, future, all) and `occurrenceStart`.
- Invalid input (unknown recurrence frequency, wrong types) is an error instead of being ignored.
- Tool failures are returned with `isError: true` instead of as successful results.
- "Add Events Only" calendar access is reported as such instead of returning empty reads.
- Notifications never receive replies, per JSON-RPC; `ping` is supported.
- Edits made in Calendar.app between calls are picked up.

### Added
- Times shown as ISO 8601 with the local offset and the weekday; ISO input with an offset is accepted.
- Timed events default to one hour; moving only the start keeps an event's length.
- `alertMinutesBefore`, moving events between calendars, clearing fields, removing repetition.
- `calendarIds` filter on list and search; results capped at 300 per call.
- MCP tool annotations (read-only / destructive hints) so clients can ask before deleting.
- Claude Desktop extension packaging (`scripts/package-mcpb.sh`), universal binary.
- Info.plist embedded in the binary.

### Changed
- Split into a library (`EventKitMCPCore`) and a thin executable (`eventkit-mcp`); 34 tests.
- Removed upstream CI, issue templates, release script and contributing guide.

## [1.0.0] - 2025-08-03

### Added
- Complete MCP server implementation for macOS Calendar access
- Seven comprehensive calendar tools:
  - `calendar_list_events` - List events within a date range
  - `calendar_list_calendars` - List all available calendars
  - `calendar_create_event` - Create new calendar events
  - `calendar_get_event` - Get detailed event information
  - `calendar_update_event` - Update existing events
  - `calendar_delete_event` - Delete events
  - `calendar_search_events` - Search events by content
- Full recurring event support with multiple recurrence patterns
- Comprehensive error handling and permission checking
- Pure Swift implementation with no external dependencies
- EventKit integration for native macOS calendar access
- Support for all-day and timed events
- Location, notes, and attendee information handling
- Alarm and recurrence rule descriptions
- Multiple date format parsing (YYYY-MM-DD and YYYY-MM-DD HH:MM)

### Technical Details
- Swift 5.9+ requirement
- macOS 13.0+ requirement
- Single compiled binary (~400KB)
- JSON-RPC 2.0 over stdout/stdin transport
- Async/await concurrency model
- Comprehensive calendar permission handling

### Documentation
- Complete README with usage examples
- Tool reference documentation
- Installation instructions for Claude Code and Claude Desktop
- Troubleshooting guide
- Architecture overview

[Unreleased]: https://github.com/VegasNative/eventkit-mcp/compare/v2.2.0...HEAD
[2.2.0]: https://github.com/VegasNative/eventkit-mcp/releases/tag/v2.2.0
[2.1.1]: https://github.com/VegasNative/eventkit-mcp/releases/tag/v2.1.1
[2.1.0]: https://github.com/VegasNative/eventkit-mcp/releases/tag/v2.1.0
[2.0.0]: https://github.com/VegasNative/eventkit-mcp/releases/tag/v2.0.0
[1.0.0]: https://github.com/alexchambers/calendar-mcp/releases/tag/v1.0.0