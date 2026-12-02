# Findings: how Claude Desktop stores Code-tab sessions

Research done read-only on one Windows 11 machine on 2026-12-01. Desktop app 6.28899.6 (Microsoft Store / MSIX build), bundled Claude Code CLI 2.1.330. Nothing was modified.
Real account IDs, org IDs, usernames and titles are replaced with placeholders.

The format is private and undocumented. It can change with any app update.

## 1. Where the data lives

### Windows

| What | Path |
|---|---|
| App data root (current builds, incl. MSIX) | `%LOCALAPPDATA%\Claude-Data\claude_<suffix>\` |
| App data root (older builds) | `%APPDATA%\Claude\` |
| Session cards | `<root>\claude-code-sessions\<accountId>\<orgId>\local_<uuid>.json` |
| Transcripts (CLI) | `%USERPROFILE%\.claude\projects\<path-slug>\<cliSessionId>.jsonl` (or `%CLAUDE_CONFIG_DIR%\projects\...`) |
| Sidebar groups, section layout, pins | `<root>\claude_desktop_config.json` → `preferences.epitaxyPrefs` |

Notes:
- `<suffix>` matches the MSIX package publisher hash (here the same string as in `WindowsApps\Claude_<ver>_x64__<suffix>`). It is random-looking, so the tool must glob `claude_*`, not hardcode it.
- On this machine `%APPDATA%\Claude\` still exists but holds only a zero-byte marker file `.user-data-left.claude_<suffix>`. That marker shows the app migrated its data out of Roaming into `Claude-Data`. The tool must check both roots and use whichever has a `claude-code-sessions` folder (possibly both).
- `<root>\README.txt` is written by the app and warns users not to move/rename the folder.

### macOS (not verified on a Mac)

Reported by community tools and issue comments, not observed here:
- Root: `~/Library/Application Support/Claude/`
- Cards: `~/Library/Application Support/Claude/claude-code-sessions/<accountId>/<orgId>/local_<uuid>.json`
- Transcripts: `~/.claude/projects/<slug>/<id>.jsonl`
- App process: `Claude` (bundle `/Applications/Claude.app`).

Whether macOS also moved to a `Claude-Data`-style root is unknown. The tool should probe both and report what it finds.

## 2. Folder layout under `claude-code-sessions`

```
claude-code-sessions\
  <accountId>\                 one per signed-in account (UUID)
    <orgId>\                   one per org/workspace (UUID)
      local_<uuid>.json        session cards (one per sidebar row)
      archived-sessions.idx    JSON index of archived cards
      deleted_<uuid>           tombstones (13 bytes: epoch milliseconds)
      account-plugins-sent.json  JSON array of plugin name strings
      scheduled-tasks.json     routines for this account/org
      backlog\tasks.json       {version, items[]}  task backlog
      waiting-input\           empty here
```

Observed: account A (older-looking folder date but active) had 339 cards; account B had 4 cards from May. Folder `LastWriteTime` on the *account* folder is not reliable for "most recent" (account A's folder date was July even though its org folder was written today). Use the newest card `lastActivityAt` or org-folder write time instead.

### `archived-sessions.idx`

```json
{"v":1,"archived":["local_<uuid>", "..."]}
```
It exactly matched the set of cards with `"isArchived": true` (10 of 10). Each card also carries `isArchived`. Safest assumption: keep both in agreement. When we transfer an archived card, add its `sessionId` to the target's idx (creating the file if missing) and record the original idx bytes for undo.

### `deleted_<uuid>` tombstones

61 tombstones, each containing a millisecond timestamp. None of them has a matching `local_<uuid>.json` (the card is removed when deleted). Two tombstone UUIDs match transcript file names, so the UUID is a session identifier.
Rules for the tool:
- Never copy tombstones.
- If the target org already has `deleted_<id>` for a card's local UUID or its `cliSessionId`, skip that card (the user deleted it in the new account), and say so.
- Optionally skip source cards whose ID has a tombstone in the source (there were none here, but another tool's author flagged this risk).

### `scheduled-tasks.json`, `backlog\`, `account-plugins-sent.json`

Account-level state, not session cards. Not transferred. `account-plugins-sent.json` lists plugins already pushed for the account. Copying it could stop the new account receiving them.

## 3. Card fields

A card is a single JSON object, UTF-8, no BOM, size up to ~120 KB. 96 distinct fields were seen across 338 parseable cards. One card was **corrupt** (121 KB of zero bytes). The tool must treat unparseable cards as "skipped: unreadable", never crash.

PowerShell 5.1 note: `Get-Content` must use `-Encoding UTF8` or non-ASCII titles are mangled.

### Core fields (present in every card)

`sessionId` (`local_<uuid>`, equals the filename), `cliSessionId` (transcript UUID), `cwd`, `originCwd`, `title` (338/339), `model`, `effort`, `permissionMode`, `isArchived`, `createdAt`, `lastActivityAt`, `lastFocusedAt` (epoch ms), `enabledMcpTools`, `remoteMcpServersConfig`, `sessionPermissionUpdates`, `alwaysAllowedReasons`, `spawnSeed`, `classifierSummaryEnabled`.

### Frequent optional fields

`titleSource`, `folderPlace {cwd, realPath}`, `gitAnchors`, `gitAnchorsFolderRealpath`, `forkedFromSessionId`, `spawnedFrom`, `priorCliSessionIds`, `lastAssistantCliSessionId`, `envScopeId`, `startedFromEnvironmentId`, `connectorKeyHolders`, `toolSurfaceSnapshot`, `postTurnSummary`, `prs`, `publishedArtifacts`, `isStarred`, `bridgeSessionIds`, `chromeTabGroupId`, …

### Content-bearing fields (never print or log)

`pendingSystemReminder`, `promptAppendSnapshot`, `postTurnSummary`, `lastTurnReport`, `promptSuggestion`, `turnWrapUp`, `sideSessionNotes`, `queuedSideSessionNotes`, `scratchPromptRecents`, `previousTitles`, `error`, `errorRows`. The tool only ever prints `title`, `cwd`, dates and counts.

### Account-specific fields

| Field | What it holds | Evidence |
|---|---|---|
| `enabledMcpTools` | `{ "<connectorUuid>:<toolName>": bool }` | Connector UUIDs differ per account: **0 overlap** between the two accounts here. |
| `remoteMcpServersConfig` | array of `{uuid, name, url, tools[]}` snapshots of the account's claude.ai connectors | Same per-account UUIDs. Contains connector URLs. |
| `connectorKeyHolders` | object, empty in samples | Name suggests connector credentials mapping. |
| `envScopeId`, `startedFromEnvironmentId` | environment UUIDs (or `builtin_*`) | 2 UUIDs + builtin. Could be per-machine or per-account; not determinable without applying. |
| `toolSurfaceSnapshot` | hashes of the tool surface + app/CLI version | Recomputed by the app; harmless. |
| `bridgeSessionIds`, `remoteControl*` | Remote Control links to claude.ai | Tied to old account's server-side sessions. |

**Decision (confirmed on a real transfer on 2026-12-02: sessions with these fields reset open and continue normally):** in the new account, old connector UUIDs point at nothing. Best case the app ignores them and re-snapshots on resume. Worst case a resumed session tries to use the old account's connector list. Default: **reset** `enabledMcpTools` → `{}`, `remoteMcpServersConfig` → `[]`, `connectorKeyHolders` → `{}` and drop `bridgeSessionIds`, so the new account's own connectors apply. The PyPI `claude-code-sessions` tool made the same choice independently. `--keep-account-fields` copies the card byte-for-byte instead. `envScopeId`/`startedFromEnvironmentId` are kept by default (`builtin_*` values are clearly not account-bound; UUID values are unknown), with a note in the README.

The transcript path is not in the card; it is found by searching `~/.claude/projects/*/<cliSessionId>.jsonl`. The slug rule observed is "replace every non-alphanumeric character in `cwd` with `-`" (verified on 4 projects; long paths may be truncated by the CLI, so search by filename rather than computing the slug).

Transcripts are not per-account: both accounts' sessions use the same `~/.claude/projects`. So an on-machine transfer only needs the cards. 333 of 338 cards in account A had a transcript; account B's 4 May-era cards had none (likely removed by the CLI's 30-day `cleanupPeriodDays`).

## 4. Sidebar groups, sections and pins

All in `<root>\claude_desktop_config.json` under `preferences.epitaxyPrefs`. Not in Local Storage / IndexedDB, not on a server (searched the whole root for a group ID; only this file matched).

| Key | Scope | Shape |
|---|---|---|
| `dframe-code-sections["<accountId>/<orgId>"]` | per account/org | `{sections:[{id, kind: pinned/routines/manual/sessions, name, order, sortBy, collapsed, shown, members[]}], migratedFrom, prefsSeeded}`. Custom groups are `kind:"manual"` with id `cg-<uuid>`. |
| `dframe-group-scopes["<accountId>/<orgId>"]` | per account/org | `{groups:[{id,name,mode}], assignments:{"code:local_<uuid>": "cg-<uuid>"}, order:{"cg-<uuid>":[...]}}` — which session is in which group. |
| `starred-local-code-sessions` | **global** (not per account) | array of `local_<uuid>` — pins. Card field `isStarred` mirrors it. |
| `dframe-local-slice.pinnedOrder` | global | pin order |

Consequences:
- **Pins** are global and keyed by `sessionId`. Because the transfer keeps `sessionId` unchanged, pins should reappear in the new account with no extra work (no problems reported after the real transfer, but not checked one by one).
- **Groups** are keyed by `"<accountId>/<orgId>"`. To carry them over, copy the source scope entry in both maps to the target key, only if the target key has no entry yet. This means rewriting `claude_desktop_config.json`, which also holds unrelated preferences and is rewritten by the app frequently. Stretch goal: opt-in `--groups`, file backed up and restored by `undo`.
- The live app also reports groups that only partly match the file (3 groups in sections, 1 in group-scopes), so the app merges both. Unverified which one is authoritative.

## 5. Files the tool must never read or touch

- `<root>\config.json` contains `oauth:tokenCache` / `oauth:tokenCacheV2` (auth tokens) next to `lastKnownAccountUuid`. Do **not** read it, even to find the current account.
- `Local Storage\`, `IndexedDB\`, `Session Storage\`, `Network\` (cookies), `buddy-tokens.json`, `ant-did`, `ant-device-registry.json`, `~/.claude/.credentials.json`.

## 6. Detecting the running app

Process name is `claude` for **both** the desktop app and the bundled CLI:
- Desktop app: `C:\Program Files\WindowsApps\Claude_<ver>_x64__<suffix>\app\Claude.exe` (MSIX) or `%LOCALAPPDATA%\AnthropicClaude\...\Claude.exe` (classic installer).
- CLI: `<root>\claude-code\<ver>\<hash>\claude.exe` or a global `claude.exe`.

Rule: refuse when any `claude` process has a path outside a `claude-code` folder, or whose path cannot be read (MSIX paths can be unreadable without elevation: treat as "app running"). The CLI alone does not block, since the tool may be run from a terminal Claude Code session. On macOS: `pgrep -x Claude`.

## 7. Community tools reviewed (behaviour only, no code reused)

| Project | License | Notes |
|---|---|---|
| mofchris/transfer-claude-sessions | MIT | PowerShell, copies cards byte-for-byte, refuses while app runs, whole-folder backup. Doesn't handle idx or tombstones. Uses `%APPDATA%\Claude` only (misses MSIX `Claude-Data`). |
| SpaceCorps/Claude-Sessions-Cli | MIT | Rust. Honors `deleted_` tombstones, reads `archived-sessions.idx`. No documented app check/backup/undo. |
| sxi9/claude-session-transfer | none visible | Python. Bundle/export with `--map` cwd remapping. Only warns if app is running. |
| MushafMughal/transfer-claude-sessions | MIT | Python skill. Manifest-based undo. Also changes CLI retention settings (we won't). |
| PyPI `claude-code-sessions` 0.19.1 | MIT | Broad tool. Strips connector snapshots by default (`--verbatim` keeps them). Journal-based undo. Refuses while app runs. |

Upstream: anthropics/claude-code#48511 (closed as stale, no official fix) and #74662 (open feature request, later marked duplicate). No official workaround as of 2026-12-01.

## 8. Confirmed on a real transfer

On 2026-12-02 the Windows PowerShell tool was used for a real transfer on the research machine: same PC, from the existing account to a newly signed-in account, with the default settings (connector fields reset). The transferred sessions appeared in the new account's Code-tab sidebar and could be opened and continued. The user reported that everything worked.

So the app accepts copied cards, and a session with reset connector fields resumes normally.

## 9. Not verified

- Pins and sidebar groups after transfer: the user reported no problems, but they were not checked one by one.
- Copying cards with `--keep-account-fields` (old connector fields kept).
- Export/import to a different computer.
- macOS layout (the Python tool passes its tests on macOS CI, with fake data only).
- What `envScopeId` UUIDs refer to.
- Whether the app needs any other index besides `archived-sessions.idx` (no other index was found in the org folder).
