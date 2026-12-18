# eventkit-mcp

An MCP server that lets Claude Desktop read and manage the calendars in the Mac's Calendar app,
through Apple's EventKit. Whatever accounts Calendar.app has (iCloud, Google, Exchange, On My Mac),
Claude sees.

- **Local only, and macOS enforces it.** The release binary runs in Apple's App Sandbox with one
  permission: calendars. The kernel blocks network access and blocks reading or writing your files,
  even if the code tried. `scripts/verify-sandbox.sh` proves this on each build.
- **No dependencies.** Foundation and EventKit only, so there is no third-party code to trust.
- **Can't contact anyone.** It does not add attendees or send invitations. One caveat: deleting
  an event that *already* has other attendees may make the calendar service notify them, and the
  tool tells Claude to confirm first.

Apple doesn't publish an MCP server for Calendar. This is a reviewed fork of
[alexchambers/calendar-mcp](https://github.com/alexchambers/calendar-mcp) (MIT), chosen because
it is small enough to read end to end (about 1,000 lines, no dependencies). The review found no
unsafe behaviour, but did find several bugs that would make edits land on the wrong event. See
[CHANGELOG.md](CHANGELOG.md) for what changed.

## Install (Claude Desktop)

Requires an Apple silicon Mac (M1 or later) on macOS 13 Ventura or later.

1. Open the **[latest release](https://github.com/VegasNative/eventkit-mcp/releases/latest)** while
   signed into GitHub and download `eventkit-mcp-<version>.mcpb`.
2. Double-click it. Claude Desktop opens and offers to install the extension: accept.
3. Ask Claude something like "what's on my calendar this week?". The first time, macOS asks
   whether **Claude** may access your calendars. Choose **Full Access**: "Add Events Only" can't
   read anything.

If you said no, or chose Add Events Only: System Settings → Privacy & Security → Calendars →
Claude → Full Access, then quit and reopen Claude. (macOS may list it as **EventKit MCP** rather
than Claude. Either way, Full Access.)

**Updating:** download the newer `.mcpb` from the same page and double-click it. It does not
update itself, on purpose: a new version should only arrive after someone has tested it.

**If macOS blocks the binary** ("can't be opened" or "unidentified developer"), that is because
it is ad-hoc signed, not notarized. The file was downloaded or AirDropped, so it carries a
quarantine flag. Clear it on the `.mcpb` before installing:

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

Dates in are local time: `2026-12-17` or `2026-12-17 14:30`, or ISO 8601 with an offset. Dates
out are ISO 8601 with the offset and the weekday.

**Repeating events.** Every occurrence of a series shares one `eventId`, so edits and deletes on
a repeating event must say which: `span` is `this` or `future` (with the `occurrenceStart` shown
in the listing), or `all` for the whole series. The server refuses to guess.

## Build

Needs the Xcode command line tools (Swift 5.9 or later).

```bash
swift test                     # 34 tests, none touch your real calendar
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
   About two minutes for seven scenarios. Claude Code stands in for Claude Desktop, so this
   narrows step 5 but does not replace it.
4. Publish as a **pre-release** on GitHub with the `.mcpb` attached.
5. Once per release with a visible change, check by hand what the scripts can't: double-click
   install in Claude Desktop, any Gatekeeper prompt, the calendar permission prompt, and a few
   real requests ("what's on Thursday", "move just next week's yoga to 6", "delete lunch with
   Pat", which should prompt a confirmation). Use a VM window (`tart run <vm>`) or a spare
   account, not your own calendars.
6. Mark the release as latest.

## Layout

- `Sources/EventKitMCPCore/Server.swift`: JSON-RPC and MCP over stdio
- `Sources/EventKitMCPCore/CalendarTools.swift`: the tools, on EventKit
- `Sources/EventKitMCPCore/ToolDefinitions.swift`: tool names, descriptions and schemas
- `Sources/EventKitMCPCore/Dates.swift`: date parsing and formatting
- `Sources/EventKitMCPCore/StdioMessageCodec.swift`: message framing, unchanged from upstream
- `Sources/eventkit-mcp/main.swift`: entry point
- `mcpb/manifest.json`: Claude Desktop extension manifest
- `mcpb/eventkit-mcp.entitlements`: the sandbox: calendars, nothing else
- `scripts/live-test/LiveTest.swift`: the live end-to-end test (run it only in a VM)
- `scripts/prompt-test/Fixture.swift`, `scripts/prompt-test/run-in-vm.sh`: the prompt test's seeded
  calendar, checks and in-VM runner
- `scripts/lib/vm.sh`: shared VM setup for both VM tests
- `scripts/vm-test.sh`, `scripts/prompt-test.sh`, `scripts/verify-sandbox.sh`,
  `scripts/package-mcpb.sh`: see above
