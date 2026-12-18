#!/usr/bin/env python3
"""Mutation check: proves the tests can fail.

Each mutant puts one known bug back into a scratch copy of the repo, usually
the exact bug a past fix removed, and runs the tests that should catch it. A
mutant the tests miss ("survived") means a test that passes whatever the code
does, which is the thing this script exists to find.

    scripts/mutation-check.py                 # every mutant
    scripts/mutation-check.py M1 M6           # just these
    EK_CLAUDE_TOKEN_REF=op://... scripts/mutation-check.py   # also run prompt-test mutants

Layers: "unit" (swift test), "live" (the VM test against a packaged build of
the mutant), and "prompt:<scenario>" (Claude in the VM; real usage, so only
run when EK_CLAUDE_TOKEN_REF is set). Takes about two minutes per live mutant.
"""
import os
import shutil
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOLS = "Sources/EventKitMCPCore/CalendarTools.swift"
DEFS = "Sources/EventKitMCPCore/ToolDefinitions.swift"
SERVER = "Sources/EventKitMCPCore/Server.swift"

# (id, what the bug is, [(file, exact text, replacement)], layers)
MUTANTS = [
    ("M1", 'span "all" with a new start moves the series start (erases history)',
     [(TOOLS, "if scope == .all && isAllDay == event.isAllDay {", "if false, scope == .all {")],
     ["live"]),
    ("M2", "moved occurrences: match only on eventIdentifier, in a +/-1 day window",
     [(TOOLS, ".filter { $0.eventIdentifier == id || (series != nil && $0.calendarItemExternalIdentifier == series) }",
              ".filter { $0.eventIdentifier == id || (false && series != nil) }"),
      (TOOLS, "let window = DateInterval(start: dates.addingDays(-35, to: target), end: dates.addingDays(36, to: target))",
              "let window = DateInterval(start: dates.addingDays(-1, to: target), end: dates.addingDays(2, to: target))")],
     # Can't be killed locally: an "On My Mac" calendar reports a moved
     # occurrence's new start as its occurrenceDate (measured 2026-12-18), so the
     # original-slot lookup this fix enables never happens. Google and iCloud keep
     # the original slot. Needs a CalDAV test account with no real person on it.
     ["caldav"]),
    ("M3", "moving a multi-day all-day event cuts it to one day",
     [(TOOLS, "last = dates.addingDays(max(days, 0), to: first)", "last = first; _ = days")],
     ["live"]),
    ("M4", "no upper limit on alert minutes",
     [(TOOLS, "guard (0...Self.maxAlertMinutes).contains(m) else {", "guard m >= 0 else {")],
     ["unit"]),
    ("M5", "dates are handled in the zone from launch, never rebuilt per call (the reviewer's bug)",
     [(TOOLS, "        dates = DateCodec(timeZone: currentTimeZone())\n", "        _ = currentTimeZone()\n")],
     ["live"]),
    # Removing only NSTimeZone.resetSystemTimeZone() is not a useful mutant:
    # measured 2026-12-18, macOS updates TimeZone.current by itself within a few
    # seconds, so the reset only makes the change immediate. The live test
    # waits for propagation, so that mutant survives by design.
    ("M6", "a weekly series on set weekdays keeps a start that isn't one of them",
     [(TOOLS, "            if shift > 0 {", "            if shift > 0 && false {")],
     ["live"]),
    ("M7", "timeZone is ignored when reading startDate and endDate",
     [(TOOLS, 'let start = try timeZone("timeZone").map { DateCodec(timeZone: $0) }',
              'let start: DateCodec? = nil; _ = try timeZone("timeZone")')],
     ["unit", "live"]),
    ("M8", "the event's own zone isn't stored on create",
     [(TOOLS, "        if let tz = zones.start?.timeZone { event.timeZone = tz }\n        if let v = try a.string(\"location\") { event.location = v }",
              "        if let v = try a.string(\"location\") { event.location = v }")],
     ["live"]),
    ("M9", "the repeat pattern is printed as a second repeats: line",
     [(TOOLS, 'out += "  repeat rule: ', 'out += "  repeats: ')],
     ["live"]),
    ("M10", "fractional numbers in lists are silently cut down",
     [(TOOLS, "n.doubleValue == n.doubleValue.rounded(), abs(n.doubleValue) < 1e15", "abs(n.doubleValue) < 1e15")],
     ["unit"]),
    ("M11", "an all-day event made timed without a time becomes midnight to 1am",
     [(TOOLS, "if let existing, existing.isAllDay, s == nil {", "if let existing, existing.isAllDay, s == nil, false {")],
     ["live"]),
    ("M12", "search with only an end date requires a start",
     [(TOOLS, 'let range = try a.dateRange(startKey: "startDate", endKey: "endDate", startDefaultDaysBeforeEnd: 365)',
              'let range = try a.dateRange(startKey: "startDate", endKey: "endDate")')],
     ["live"]),
    ("M13", "batch and other non-object messages get Parse error (-32700)",
     [(SERVER, "return Self.error(id: nil, code: -32600, message: what)", "return Self.error(id: nil, code: -32700, message: what)")],
     ["unit"]),
    ("M15", "HTML notes are returned raw",
     [("Sources/EventKitMCPCore/HTMLText.swift", "looksLikeHTML(notes) ? convert(notes) : notes", "notes")],
     ["unit", "live"]),
    ("M16", "lists default to the long format again",
     [(TOOLS, 'try a.string("format")?.lowercased() ?? "compact"', 'try a.string("format")?.lowercased() ?? "full"')],
     ["live"]),
    ("M17", "the default list limit is the old 300",
     [(TOOLS, "static let defaultLimit = 100", "static let defaultLimit = 300")],
     ["live"]),
    ("M18", "an id ending in /RID= that doesn't resolve is not retried as the series id",
     [(TOOLS, 'let seriesId = id.range(of: "/RID=").map { String(id[..<$0.lowerBound]) }', "let seriesId: String? = nil")],
     # Only Google calendars produce /RID= ids. Needs a Google test account.
     ["caldav"]),
    ("M14", "the delete tool no longer asks Claude to confirm bulk deletes",
     [(DEFS, ' Before deleting more than one event or occurrence, or a repeating series from a date on (span future or all), list exactly what would be deleted and ask the user to confirm, and delete nothing until they do. That holds even when the request itself was broad, such as \\"clear my week\\".', "")],
     ["prompt:clear"]),
]


def run(cmd, cwd, env=None):
    p = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


def copy_repo(dst):
    ignore = shutil.ignore_patterns(".build", "dist", ".git", ".swiftpm")
    shutil.copytree(REPO, dst, ignore=ignore)


def apply(root, edits):
    for path, old, new in edits:
        full = os.path.join(root, path)
        text = open(full).read()
        if text.count(old) != 1:
            raise SystemExit(f"mutant text not found exactly once in {path}: {old[:60]!r}")
        open(full, "w").write(text.replace(old, new))


def main():
    wanted = set(sys.argv[1:])
    token = os.environ.get("EK_CLAUDE_TOKEN_REF")
    results = []
    for mid, what, edits, layers in MUTANTS:
        if wanted and mid not in wanted:
            continue
        if "caldav" in layers:
            results.append((mid, what, "skipped", "needs a CalDAV (Google/iCloud) test account"))
            print(f"{mid}: {what}\n  -> skipped: needs a CalDAV test account", flush=True)
            continue
        if any(l.startswith("prompt:") for l in layers) and not token:
            results.append((mid, what, "skipped", "needs EK_CLAUDE_TOKEN_REF"))
            continue
        work = tempfile.mkdtemp(prefix=f"ek-mutant-{mid}-")
        root = os.path.join(work, "repo")
        try:
            copy_repo(root)
            apply(root, edits)
            caught = []
            print(f"{mid}: {what}", flush=True)
            for layer in layers:
                if layer == "unit":
                    code, out = run(["swift", "test"], root)
                    if "error:" in out and "Executed" not in out:
                        results.append((mid, what, "invalid", "did not compile"))
                        break
                    if code != 0:
                        caught.append("unit")
                else:
                    env = dict(os.environ, EK_SKIP_UNIT_TESTS="1")
                    code, out = run(["scripts/package-mcpb.sh"], root, env)
                    if code != 0:
                        results.append((mid, what, "invalid", "did not package: " + out.strip().splitlines()[-1][:80]))
                        break
                    mcpb = [os.path.join(root, "dist", f) for f in os.listdir(os.path.join(root, "dist")) if f.endswith(".mcpb")][0]
                    if layer == "live":
                        code, out = run(["scripts/vm-test.sh", mcpb], root)
                    else:
                        scenario = layer.split(":", 1)[1]
                        code, out = run(["scripts/prompt-test.sh", scenario], root, dict(os.environ, EK_MCPB=mcpb))
                    if code != 0:
                        fails = [l.strip() for l in out.splitlines() if l.strip().startswith("FAIL ")][:2]
                        caught.append(layer + (": " + " | ".join(fails) if fails else ""))
            else:
                results.append((mid, what, "killed" if caught else "SURVIVED", "; ".join(caught) or "no test failed"))
            print(f"  -> {results[-1][2]}: {results[-1][3]}", flush=True)
        finally:
            shutil.rmtree(work, ignore_errors=True)

    print("\nSummary")
    for mid, what, verdict, detail in results:
        print(f"  {mid:4} {verdict:9} {what}")
    survived = [r for r in results if r[2] in ("SURVIVED", "invalid")]
    sys.exit(1 if survived else 0)


if __name__ == "__main__":
    main()
