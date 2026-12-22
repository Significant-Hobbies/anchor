# MCP and export

Anchor can export files, expose its local read-only MCP server, and accept
device-targeted commands from an authorized private iCloud connection.

The retired Hub connection is documented in the
[historical account qualification](hub-account-qualification-2026-09-07.md).

## MCP server

`anchor-mcp` speaks JSON-RPC 2.0 over stdio — the transport MCP clients expect.
The repository builds it as a developer tool; it is not currently bundled with
the signed Mac app. macOS protects Anchor's app-group store, so a terminal or MCP
client may need user-granted Full Disk Access before the tool can read that store.
The server opens it with CloudKit off and never writes to it.

```bash
swift build -c release
codex mcp add anchor -- "$PWD/.build/release/anchor-mcp"
```

Anchor deliberately does not show this command in Settings until the release app
can provide a signed, app-mediated bridge to its protected store.

### Tools

| Tool | Answers |
| --- | --- |
| `focus_overview` | Hours focused, sessions, completion rate, interruption rate, streaks |
| `list_sessions` | Recent sessions with goal, project, tags, entry notes, length, outcome, and interruptions |
| `distraction_patterns` | Counts by category, internal/external split, break rates, recurring themes |
| `goal_progress` | Time and interruptions per goal |
| `best_hours` | Focused time and interruptions by hour of day |
| `search_distractions` | Free-text search across notes, saved tags, keywords and categories |
| `work_patterns` | Project, tag and distraction-timing breakdowns |
| `machine_presence` | Aggregate active, tracked and untracked computer time |
| `daily_review` | One day's planned and timed-observed time, untimed completion count, largest gaps, causal evidence, and suggestions — never an adherence score |
| `daily_measurement_counts` | Content-free daily counts of started and completed sessions, planned and completed blocks, and divergences; includes the date window and explicit gaps, with no record text or IDs |
| `export_workbook` | Writes an `.xlsx` to a path you give it |

History tools take an optional `since_days`; `daily_review` takes `days_ago`.
`daily_measurement_counts` takes `days` (default 10, bounded to 1–31). Its
`startedSessions` count includes in-progress sessions; `completedSessions`
counts only finished sessions completed normally. Empty days mean no matching
stored records were found and do not prove that the app was unused. Next-day
plan adjustments are not stored. Dates use the current device timezone and ISO
calendar form.
Everything except `export_workbook` is read-only; the server never mutates your
history.

### Diagnostics

```bash
anchor-mcp --diagnose
```

Reports whether Apple Intelligence is usable here, which store is in use, and how
a fixed set of sample notes actually get categorised. Tagging quality is otherwise
invisible until it has already mislabelled a week of your data. Expect `8/8` and
`4/4`; anything less means a prompt regressed.

## Private iCloud remote commands

Enable Remote commands in Settings → Connected apps on the Mac or iPhone
that should execute commands. The device verifies its Apple Account, creates its
private command zone, and publishes a heartbeat with a new consent generation.
The device ID is stored in a ThisDeviceOnly Keychain item; restored preferences
cannot grant consent on a different device.
The Mac can process commands while its menu-bar process is alive. The iPhone
polls while its scene is active. Sync now checks the queue immediately. Turning
the feature off invalidates local consent before attempting to publish the
revocation to iCloud.

The gateway discovers a recently connected device and submits a command to its
private iCloud zone. Commands target the device's UUID and current consent
generation and expire within five minutes. The native app claims each command
by first writing a durable local unconfirmed receipt, then using the CloudKit
change tag, and only then invokes its existing timer or planner logic. A terminal receipt can be
retried after a failed upload without running the command a second time. A
known server rejection before execution allows the pending command to retry
within its expiry. An interruption or ambiguous claim before durable completion
leaves an unconfirmed result. Queued
commands cannot be treated as applied until the device acknowledges them.

### CloudKit wire contract

The private zone is `AnchorAgentCommands`. All UUID fields use uppercase
UUID strings; names are the relevant prefix followed by the UUID. Timestamps
use CloudKit Timestamp fields, and boolean flags use Int64 values 0 or 1.

| Record type | Record name | Fields |
| --- | --- | --- |
| AnchorAgentDevice | device-UUID | String: deviceID, platform, consentGeneration, activeSessionID (optional), sessionState, capabilitiesJSON. Timestamp: observedAt. Int64: enabled, capturePresented. |
| AnchorAgentCommand | command-UUID | String: commandID, targetDeviceID, consentGeneration, action, expectedSessionID (optional), argsJSON, status. Timestamp: issuedAt, expiresAt, claimedAt (optional). |
| AnchorAgentReceipt | receipt-UUID | String: commandID, targetDeviceID, consentGeneration, action, status, sessionID (optional), sessionState, resultJSON (optional), errorCode (optional). Timestamp: completedAt. Int64: capturePresented. |

The command indexes must make targetDeviceID queryable and expiresAt both
queryable and sortable. Promote the
additive record definitions to the production CloudKit schema before releasing
the app. Export the existing development schema and merge the
[three-type fragment](../Apps/CloudKit/AnchorAgentCommands.fragment.ckschema)
into that export while preserving every existing definition. Import the merged
schema in development and verify its additions before promoting production.
The fragment must never be imported by itself because schema import is a full
replacement. The app verifies the private command query before registering
consent.
The device exposes no note text, external integration identifiers or learned
keywords through this command zone. The receipt's resultJSON contains only
affectedRecordIDs (up to 500 UUIDs) and affectedRecordCount for planner actions.
Its status is applied, failed or unconfirmed. Fixed error codes describe the
reason without sharing underlying errors.

### Commands

The action determines the allowed JSON keys. Dates inside argsJSON are ISO8601
timestamps, and expectedUpdatedAt is the observed record's millisecond version.
The expectedSessionID field is required for actions targeting an active timer;
start and planner commands omit it. Planner commands require an idle controller
and no pending local edits. A capture must be declined explicitly before
another timer command. Declining an empty capture is supported; native
presentations report only a boolean when their owner has entered a draft, and
the device refuses remote dismissal while any such draft exists.

| Action | Required arguments | Optional arguments |
| --- | --- | --- |
| start_focus | intent, minutes | goalID, projectID, planBlockID, tagIDStrings |
| pause_focus, resume_focus, capture_distraction, dismiss_capture | None | None |
| extend_focus | minutes | None |
| end_focus | None | reason (endedEarly only) |
| copy_day | sourceDay, targetDay, timeZone | entryIDs |
| materialize_day | day, timeZone | None |
| reconcile_template | templateID, expectedUpdatedAt, from, timeZone | None |
| create_block | blockID, title, plannedStart, plannedSeconds, kind, flexibility | projectID |
| update_block | blockID, title, plannedStart, plannedSeconds, kind, flexibility, expectedUpdatedAt | projectID |
| delete_block | blockID, expectedUpdatedAt | None |
| create_template | templateID, title, startMinutesFromMidnight, plannedSeconds, weekdayMask, kind, flexibility, day, timeZone | projectID |
| update_template | templateID, title, startMinutesFromMidnight, plannedSeconds, weekdayMask, kind, flexibility, expectedUpdatedAt, timeZone | projectID |
| archive_template | templateID, expectedUpdatedAt, timeZone | None |
| set_three_thing_title | dayKey, slot, title, expectedVersion | None |
| set_three_thing_done | dayKey, slot, checked, expectedVersion | None |
| update_session_metadata | sessionID, intent, tagIDStrings, expectedVersion | projectID |
| update_distraction_metadata | distractionID, tagIDStrings, handled, expectedVersion | distractionKind |
| add_checklist_item | itemID, dayKey, title, checklistKind, expectedVersion | None |
| rename_checklist_item | itemID, dayKey, title, expectedVersion | None |
| remove_checklist_item | itemID, dayKey, expectedVersion | None |
| set_checklist_checked | itemID, dayKey, checked, expectedVersion | None |
| set_checklist_number | itemID, dayKey, number (number or null), expectedVersion | None |
| create_actual_entry | entryID, title, startedAt, endedAt | None |
| update_actual_entry | entryID, title, startedAt, endedAt, expectedVersion | None |
| delete_actual_entry | entryID, expectedVersion | None |
| create_time_log | blockID, title, startedAt, endedAt (timestamp or null), kind | projectID |
| update_time_log | blockID, title, startedAt, endedAt (timestamp or null), kind, expectedUpdatedAt | projectID |
| delete_time_log | blockID, expectedUpdatedAt | None |
| set_habit_completed | habitID, dayKey, timeZone, checked, expectedVersion | None |
| place_habit | habitID, blockID, dayKey, timeZone, plannedStart, plannedSeconds, expectedVersion | None |
| record_day_confirmation | dayKey, timeZone, decision, expectedVersion | None |
| save_planner_check_in | blockID, outcome, expectedUpdatedAt, expectedVersion (version or null) | None |

The editable-field update commands take a full replacement for the listed
fields. A missing projectID clears the project. Private details and behavior
classification remain in the native store. The native service validates
unstarted standalone blocks, protects linked records and execution history, and
reconciles only eligible future ordinary recurring occurrences.

The Three Things commands use the device's current day and its local tomorrow
for titles and current day for completion, with an ISO `YYYY-MM-DD` dayKey and
slot 0–2. An empty title removes that slot. Existing native priority identity
and completion behavior is preserved. `expectedVersion` is the exact SHA256
version returned by `anchor_get_three_things`, checked within the same
continuity transaction as the write. History metadata edits require finished
sessions and the exact safe projection version from `anchor_get_native_records`.
Session edits change intent, project and reusable tags; distraction edits
change tags, handled state and an explicitly chosen category. Private note
content, learned keywords, integration identities and unexposed legacy tag
values remain private. An omitted project clears the project. An omitted
distractionKind preserves the current classification and its lock.
Checklist commands accept the complete structured-day snapshot version from
`anchor_get_checklist`, an ISO `dayKey`, and a stable item UUID. Checkbox and
number items follow the existing native edit date window and archival rules.
Explicit null clears a numeric reading; zero is a valid reading. Removed item
identities cannot be reused; previous readings and private notes stay archived.
Text checklist items and notes remain private.
Manual actual entries are independent Review copies. Their title and time can
be written using the safe record version, with any private reflection preserved.
Deleting an unseen reflection requires the native editor. Timetable time logs
use the existing wall-clock `Log time` behavior, with explicit null `endedAt`
for an ongoing span; the edit updates the same independent Review copy if one
already exists. Timer-, template- or integration-owned spans remain protected.
The habit and day-confirmation actions require the day-level version from
`anchor_get_planner_day` and use the native schedule, placement and completion
services. Check-ins support the structured `Successful` and `Unsuccessful`
outcomes. A new check-in uses explicit null `expectedVersion`; an existing
check-in uses its exact safe record version. The blocked outcome and its
explanation remain available in the private native editor.

### Device execution fallback

Settings → Connected apps → Device execution is a separate, explicit device
enrollment. While the Mac process is running, or the iPhone/iPad is active, an
enrolled device can receive signed requests if the direct iCloud route is
unavailable. The enrolled Apple owner, current app access and persistent store
must be valid before an operation runs. Turning it off stops local claims
immediately; revocation can be retried if connectivity is interrupted.
An Apple Account change invalidates outstanding requests. An open world can
resume only after a fresh check matches the owner already bound to it;
an inactive device defers this check until it is active. If the owner differs,
is unknown or cannot be verified, quit and reopen Anchor before enabling
execution again.

The fallback supports `anchor_get_native_state`, `anchor_get_native_plan_block`
by exact UUID, `anchor_get_native_records`, `anchor_get_three_things`, `anchor_get_checklist`,
`anchor_get_planner_day`, `anchor_get_native_analytics`, and `anchor_execute_command` using the preceding action and argument contracts. A native block read returns the committed millisecond
`updatedAt` value as `expectedUpdatedAt` for later edits. It exposes the same
planner metadata as direct iCloud, without private details or integration IDs.
The native executor, version checks, empty-capture protection and linked
reminder handling are shared with the direct command path. A stable command
UUID cannot execute twice on the same device across the two transports. A
contended receipt lock reports an unconfirmed result. Large planner receipts
return at most 250 affected UUIDs and retain the complete affected count.
The bounded native record read accepts `kind` and an exact UUID `id`, or a
paginated list with optional `offset` (0–10,000) and `limit` (1–20). Kinds
`planBlock`, `focusSession`, `distraction`, `habitCompletion`,
`dayPlanConfirmation`, `machineActivityDay`, `divergenceEvent`, `actualEntry`
and `plannerCheckIn` require a
half-open `from`/`to` ISO date-time interval of at most 366 days when listing.
Manual actual entries include spans that overlap that interval.
Kinds `savedTag`, `project`, `goal`, `scheduleTemplate` and `preferences` list
without dates. The response contains `records` and `nextOffset`; each record
contains `id`, a deterministic safe-projection SHA256 `version`, and allowlisted
`data`. Exact reads reject ambiguous or missing IDs. An oversized page is
shortened to the transport limit, with further rows available by offset. The
Three Things read takes `day` (ISO date) and returns that day, its optimistic
version, and the set slots. The checklist read takes `day` (ISO date), optional `offset` and `limit`, and
returns the full structured-day snapshot version, `items` and `nextOffset`.
Items expose ID, title, checkbox/number kind, archival state and that day's
checked or numeric reading. Archived items appear only for days with a recorded
structured reading. The read previews local legacy imports without committing
changes; private text items and note contents are excluded from every result.
The planner-day read accepts `day` (ISO calendar date), `timeZone` (IANA zone)
and optional `habitID`. It reports the current day's confirmation when the habit
is omitted, or the specific habit, its completion and placed occurrence when
provided. Its composite version includes the observed schedule baseline but
never returns the raw revision string or private notes.
The native analytics read accepts a half-open `from`/`to` date-time interval of
at most 366 days, `timeZone` (IANA zone), `metric`, and optional `offset` and
`limit`. Metrics are `overview`, `project`, `tag`, `goal`, `distraction`, `hour`,
`weekday`, `day`, `distractionTiming` and `machinePresence`. It returns rows
and `nextOffset` using the existing `AnalyticsEngine` calculations on sanitised
session snapshots. Private keyword and note analysis stays on-device.
For planner edit preconditions, continue to use `data.updatedAt` or the
`expectedUpdatedAt` from the existing exact block read rather than the new
safe-projection hash. Direct iCloud remains the journal's source and ordinary
cloud reads are unchanged.

## Export formats

`.xlsx`, sessions CSV, distractions CSV, day-plan CSV, schedule-change CSV, and
JSON — all from `ExportBuilder`, all built on the same snapshots the app reads,
so no format can disagree with the UI.

Raw session rows include their project, reusable tags, entry notes, focus timing,
and aggregate computer-active/away duration.
Raw distraction rows include their editable text and reusable tags.

The workbook has eight sheets: **Summary**, **Day plan**, **Schedule changes**,
**Sessions**, **Distractions**, **By goal**, **By distraction**, **By day**. Raw
rows come first so nothing is hidden behind a rollup.

CSV quoting follows RFC 4180 — distraction notes are free text and routinely
contain commas, quotes and newlines.

## The xlsx writer

An `.xlsx` is a ZIP of XML parts, so writing real spreadsheets with no third-party
dependency meant writing both. `ZipWriter` stores entries uncompressed (method 0),
which is fully valid ZIP that Excel and Numbers accept — a larger file in exchange
for no dependency to audit and no binary to trust. CRC32 is table-based, and the
DOS timestamp is fixed per archive so identical input produces identical bytes.

`XLSXWriter` uses inline strings rather than a shared-string table (simpler, and
the size difference is irrelevant at focus-log scale) and a five-entry style table
so dates, percentages and two-decimal numbers arrive already formatted rather than
as bare numbers you have to fix by hand.

The parts that actually bite are covered by tests: Excel's 1899-12-30 date epoch,
column letters rolling past Z, sheet names that must be unique and under 31
characters with reserved punctuation stripped, and XML escaping that drops control
characters instead of encoding them. One test writes a real workbook and runs
`unzip -t` over it, which verifies every entry's CRC — the difference between an
archive that is valid and one that is merely labelled correctly.
