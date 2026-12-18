# eventkit-mcp

An MCP server that lets Claude Desktop read and manage the calendars in the Mac's Calendar app,
through Apple's EventKit. Whatever accounts Calendar.app has (iCloud, Google, Exchange, On My Mac),
Claude sees.

- **Local only, and macOS enforces it.** The release binary runs in Apple's App Sandbox with one
  permission: calendars. The kernel blocks network access and blocks reading or writing your files,
  even if the code tried. `scripts/verify-sandbox.sh` proves this on each build.
- **No dependencies.** Foundation and EventKit only, so there is no third-party code to trust.
- **Can't invite anyone.** It does not add attendees or send invitations. One caveat: changing
  or deleting an event that *already* has other attendees may make the calendar service (iCloud,
  Google, Exchange) send them an update, so the tools tell Claude to confirm with you first.

Apple doesn't publish an MCP server for Calendar. This is a reviewed fork of
[alexchambers/calendar-mcp](https://github.com/alexchambers/calendar-mcp) (MIT), chosen because
it is small enough to read end to end (about 1,000 lines, no dependencies). The review found no
unsafe behaviour, but did find several bugs that would make edits land on the wrong event. See
[CHANGELOG.md](CHANGELOG.md) for what changed.

## Install (Claude Desktop)

Requires an Apple silicon Mac (M1 or later) on macOS 13 Ventura or later.

1. Open the **[latest release](https://github.com/VegasNative/eventkit-mcp/releases/latest)** and
   download `eventkit-mcp-<version>.mcpb`.
2. Double-click it. Claude Desktop opens and offers to install **EventKit MCP**: click Install,
   then Install again to confirm.

   Claude Desktop shows a red warning that installing "will grant this extension access to
   everything on your computer" and that the developer is unverified. It says that about every
   extension from outside its own directory. This one runs in Apple's App Sandbox with calendar
   access only, so macOS itself stops it from touching anything else (see the top of this page).
3. Ask Claude something like "what's on my calendar this week?". The first time, macOS asks:
   **"EventKit MCP" would like full access to your Calendar.** Choose **Allow Full Access**.

If you chose Don't Allow: System Settings → Privacy & Security → Calendars → **EventKit MCP** →
on, then quit and reopen Claude.

**Updating:** download the newer `.mcpb` from the same page and double-click it, then quit and
reopen Claude: conversations that were already open keep using the old version until you do.
It does not update itself, on purpose: a new version should only arrive after someone has tested
it.

**If macOS blocks the server** ("can't be opened" or "unidentified developer"): it is ad-hoc
signed, not notarized. In testing on macOS 26 this didn't happen, because Claude Desktop doesn't
pass the download's quarantine flag on when it unpacks the extension. If it does happen to you,
clear the flag on the `.mcpb` and install again:

```bash
xattr -d com.apple.quarantine ~/Downloads/eventkit-mcp-*.mcpb
```

### Without the extension

Build (below), then add to `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "calendar": { "command": "/absolute/path/to/eventkit-mcp" }
  }
}
```

and restart Claude Desktop. Claude Code: `claude mcp add calendar -s user /absolute/path/to/eventkit-mcp`.

## Things to ask

Plain requests work. Some examples:

- "What's on my calendar this week?" or "Am I free Thursday afternoon?"
- "Add dinner with Madeleine on Friday at 7."
- "Move my dentist appointment to Tuesday at 2pm."
- "I can't make yoga next Monday. Take just that one off." Only that occurrence goes; the rest
  of the series stays.
- "Starting next month, my Tuesday standup moves to 9:30." Changes that occurrence and every
  later one; earlier ones stay put.
- "All my standups are at 9:30 now." Changes the time on every occurrence, past ones included,
  without moving the series' dates.
- "I'll be in Milwaukee: add lunch with Kenzie Tuesday at noon Milwaukee time." Stored as noon
  Central, and shown correctly wherever you are.
- "Block out my flight Friday, leaving Seattle at noon and landing at 7pm Central." One event,
  with the start and end each in their own zone; the conversion, daylight saving included, is
  done by macOS, not by Claude's arithmetic.
- "What does my Wednesday look like in Milwaukee time?"
- "Make book club repeat every other Wednesday" or "on the 15th of every month." (Patterns like
  "the first Wednesday of the month" aren't supported yet.)
- "Find anything about the school play." Searches titles, locations and notes.
- "Remind me an hour before my flight." Adds an alert to an existing event.

Before deleting more than one event, or a whole series, Claude lists exactly what would go and
asks first. "Clear my week" will not empty your week without a yes.

## Tools

| Tool | Does |
|---|---|
| `calendar_list_calendars` | Calendars, with ids, account, writable or not |
| `calendar_list_events` | Events in a date range, optionally only some calendars |
| `calendar_search_events` | Text search over title, location and notes |
| `calendar_get_event` | One event in full: notes, repetition, alerts, attendees |
| `calendar_create_event` | New event, optionally repeating, with alerts |
| `calendar_update_event` | Change only the fields given |
| `calendar_delete_event` | Delete |

**Lists are compact.** List and search return one line per event (time, title, calendar,
location, `eventId`, and `occurrenceStart` for repeating events), at most 100 unless `limit` says
otherwise (up to 500). `format: "full"` gives the longer form. Notes, alerts and attendees come
from `calendar_get_event`, so a busy two-month calendar no longer fills Claude's context.

**Notes come back as plain text.** Google invites store their description as HTML; the server
turns it into readable text (links keep their address) and searches that text. The notes stored
in your calendar are never changed. Notes are the event's own content, so whatever is in them,
such as a meeting link with its password, is what Claude sees.

Dates in are the Mac's local time unless a `timeZone` is given: `2026-12-17` or
`2026-12-17 14:30`, or ISO 8601 with an offset. Dates out are ISO 8601 with the offset and the
weekday, and every reply starts by naming the zone it uses. The server re-reads the Mac's time
zone on every call, so travelling doesn't need a restart.

**Time zones.** `timeZone` (and `endTimeZone`, for travel) take region names such as
`America/Chicago`, not abbreviations like CST, which are ambiguous and ignore daylight saving.
An event created in another zone keeps it, and listings show it in both. All-day events have no
zone: they cover the same dates everywhere.

**Repeating events.** Every occurrence of a series shares one `eventId`, so edits and deletes on
a repeating event must say which: `span` is `this` or `future` (with the `occurrenceStart` shown
in the listing), or `all` for the whole series. The server refuses to guess. With `all`, a new
start changes only the time of day, so the series keeps its history; to move the whole series
to other days, also pass the `occurrenceStart` of the occurrence being moved, and every
occurrence shifts by the same amount.

## Troubleshooting

**Claude says it has no calendar access.** System Settings → Privacy & Security → Calendars:
turn **EventKit MCP** on, with **Full Access**, then quit and reopen Claude. "Add Events Only"
counts as no access, because it can't read anything. If it isn't in the list, ask Claude a
calendar question once, so that macOS asks.

**Claude doesn't seem to have the calendar tools.** Claude Desktop → Settings → Extensions:
check that **EventKit MCP** is installed and turned on, then quit and reopen Claude. If it is
on but failing, the cause is usually that macOS blocked the binary (see the quarantine note
under Install).

**Logs.** Claude Desktop writes each extension's log to `~/Library/Logs/Claude/`, as
`mcp-server-<name>.log`. The server logs only protocol-level messages, never event contents, so
the log is safe to share when reporting a problem.

**An edit landed on the wrong occurrence of a repeating event.** That should be impossible: the
server refuses edits to repeating events that don't say which occurrence. If it happens, please
open an issue with the request you made.

## Build

Needs the Xcode command line tools (Swift 5.9 or later).

```bash
swift test                     # 42 tests, none touch your real calendar
swift build -c release         # .build/release/eventkit-mcp (unsandboxed dev build)
scripts/package-mcpb.sh        # tests, sandboxed arm64 build, sandbox check, dist/*.mcpb
scripts/verify-sandbox.sh      # the sandbox check on its own
```

The dev build from `swift build` is **not** sandboxed. Only the packaged binary is.

## Release checklist

1. `scripts/package-mcpb.sh`: unit tests, sandboxed build, sandbox check.
2. `scripts/vm-test.sh`: the live test, in a disposable headless macOS VM (about 35 seconds).
   It checks the exact `.mcpb`, against real EventKit: creating events, a one-day all-day
   event, ranges that include their last day, a weekly series, moving *one* occurrence and
   checking the rest stayed put, cancelling from an occurrence on, search, delete, and
   rejection of bad input. Every result is checked in EventKit directly, not taken from the
   server's replies. One-time setup is in the script's header.
3. `scripts/prompt-test.sh` (optional, uses real Claude usage): Claude Code, headless in a
   disposable VM, gets plain requests the way a person would type them ("move my dentist
   appointment to Tuesday at 2pm", "take just that one yoga session off") against a seeded
   calendar, and the results are checked in EventKit. This catches Claude picking the wrong
   event, occurrence or scope, which the live test cannot. It needs a token from
   `claude setup-token`, read from 1Password (`EK_CLAUDE_TOKEN_REF`); see the script's header.
   About three minutes for eleven scenarios. Claude Code stands in for Claude Desktop, so this
   narrows step 5 but does not replace it.
4. `scripts/mutation-check.py` (after a fix, or when tests change): proves the tests can fail.
   Each mutant puts one known bug back, usually the exact bug a past fix removed, and runs the
   tests that should catch it. A surviving mutant means a test that passes whatever the code
   does. About two minutes per mutant. Two are skipped on purpose and say why: one needs a
   CalDAV (Google or iCloud) test account, and the prompt-test mutant needs `EK_CLAUDE_TOKEN_REF`.
5. Publish as a **pre-release** on GitHub with the `.mcpb` attached.
6. Once per release with a visible change, check by hand what the scripts can't: double-click
   install in Claude Desktop, any Gatekeeper prompt, the calendar permission prompt, and a few
   real requests ("what's on Thursday", "move just next week's yoga to 6", "delete lunch with
   Kenzie", which should prompt a confirmation). Use a VM window (`tart run <vm>`) or a spare
   account, not your own calendars.
7. Mark the release as latest.

## Contributing

Issues and pull requests are welcome. Keep the two things that make this easy to trust: **no
third-party dependencies** and **no permissions beyond calendars**. A change that needs network
or file access belongs in a different project. Run `scripts/package-mcpb.sh` before sending a
change; it runs the tests and the sandbox check.

## Layout

- `Sources/EventKitMCPCore/Server.swift`: JSON-RPC and MCP over stdio
- `Sources/EventKitMCPCore/CalendarTools.swift`: the tools, on EventKit
- `Sources/EventKitMCPCore/ToolDefinitions.swift`: tool names, descriptions and schemas
- `Sources/EventKitMCPCore/Dates.swift`: date parsing and formatting
- `Sources/EventKitMCPCore/StdioMessageCodec.swift`: message framing, unchanged from upstream
- `Sources/eventkit-mcp/main.swift`: entry point
- `mcpb/manifest.json`: Claude Desktop extension manifest
- `mcpb/icon.png`: the extension's icon, drawn by `scripts/make-icon.swift` (original artwork,
  deliberately not Apple's Calendar icon)
- `mcpb/eventkit-mcp.entitlements`: the sandbox: calendars, nothing else
- `scripts/live-test/LiveTest.swift`: the live end-to-end test (run it only in a VM)
- `scripts/prompt-test/Fixture.swift`, `scripts/prompt-test/run-in-vm.sh`: the prompt test's seeded
  calendar, checks and in-VM runner
- `scripts/lib/vm.sh`: shared VM setup for both VM tests
- `scripts/vm-test.sh`, `scripts/prompt-test.sh`, `scripts/verify-sandbox.sh`,
  `scripts/package-mcpb.sh`: see above
