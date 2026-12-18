# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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

[Unreleased]: https://github.com/alexchambers/calendar-mcp/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/alexchambers/calendar-mcp/releases/tag/v1.0.0