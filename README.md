# eventkit-mcp

An MCP server that lets Claude Desktop read and manage the calendars in the Mac's Calendar app,
through Apple's EventKit. Whatever accounts Calendar.app has (iCloud, Google, Exchange, On My Mac),
Claude sees.

- **Local only.** No network connections, no files read or written, no shell commands. It talks
  to EventKit and to Claude over stdin/stdout, and nothing else.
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

1. Get `eventkit-mcp-<version>.mcpb` (built below, or handed to you).
2. Double-click it. Claude Desktop opens and offers to install the extension: accept.
3. Ask Claude something like "what's on my calendar this week?". The first time, macOS asks
   whether **Claude** may access your calendars. Choose **Full Access**: "Add Events Only" can't
   read anything.

If you said no, or chose Add Events Only: System Settings → Privacy & Security → Calendars →
Claude → Full Access, then quit and reopen Claude.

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

Needs the Xcode command line tools (Swift 5.9 or later). Runs on macOS 13 or later.

```bash
swift test                     # 34 tests, none touch your real calendar
swift build -c release         # .build/release/eventkit-mcp
scripts/package-mcpb.sh        # tests, universal build, dist/eventkit-mcp-<version>.mcpb
```

To bump the version, change it in `Resources/Info.plist`, `mcpb/manifest.json` and
`MCPServer.version` (the packaging script checks the first two match).

## Layout

- `Sources/EventKitMCPCore/Server.swift`: JSON-RPC and MCP over stdio
- `Sources/EventKitMCPCore/CalendarTools.swift`: the tools, on EventKit
- `Sources/EventKitMCPCore/ToolDefinitions.swift`: tool names, descriptions and schemas
- `Sources/EventKitMCPCore/Dates.swift`: date parsing and formatting
- `Sources/EventKitMCPCore/StdioMessageCodec.swift`: message framing, unchanged from upstream
- `Sources/eventkit-mcp/main.swift`: entry point
- `mcpb/manifest.json`: Claude Desktop extension manifest
