# Changelog

## 0.1.0 - 2026-12-01

First release.

- PowerShell 5.1 script (`claude-session-transfer.ps1`) and Python 3 CLI (`claude_session_transfer.py`) with the same commands: `list`, `transfer`, `backup`, `undo`, `export`, `import`.
- Dry run by default; `--apply` refuses while the Claude desktop app is running, makes a backup zip first and writes an undo manifest.
- Skips cards that already exist, were deleted (tombstones) in either account, are archived (unless `--archived`), are unreadable, or have no conversation file.
- Resets account-specific connector fields in copies by default (`--keep-account-fields` to copy as-is). All other bytes are preserved.
- Keeps `archived-sessions.idx` in step with archived cards.
- Optional `--groups` copies custom sidebar groups (Windows PowerShell 5.1 or Python).
- Export/import between computers with automatic home-folder remapping and `--map OLD=NEW`.
- Pester and pytest suites on fake fixtures; GitHub Actions CI on Windows and macOS.
- Known limits: macOS layout unverified; behaviour of the app with reset connector fields, transferred groups and pins not yet confirmed on a real transfer.
