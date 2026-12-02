# claude-session-transfer

> **Unofficial. Not affiliated with Anthropic. Relies on the app's private file format, which may change with updates.**

When you sign in to the Claude desktop app with a different email, the **Code tab** sidebar goes empty. Your old sessions are not lost. They are still on your computer, but the app only shows the ones that belong to the account you are signed in with.

This tool copies the sidebar entries ("session cards") from your old account to your new one, so the old sessions show up again.

Version 0.1.0 · Windows: confirmed on a real transfer (same PC, new account) · macOS: not tested on a real Mac yet

**Status:** On Windows, a real transfer from an existing account to a new one on the same PC worked: the sessions appeared in the new account's Code tab and could be continued. Moving to a different PC (export/import) and the Mac version have only been tested with fake data so far, so preview first and try one project with `--only` before doing everything.

## What it does and doesn't do

**It does:**
- Copy your local Code-tab sessions from one account to another **on the same computer**.
- Preview everything first. Nothing changes unless you add `--apply`.
- Make a backup zip before every change, and let you **undo** it.
- Optionally copy your custom sidebar groups (`--groups`). Pinned sessions usually come back on their own.

**It can't move:**
- **Cloud sessions** (the ones with a ☁️ icon). They are stored by Anthropic, not on your computer.
- **claude.ai chats, Projects, or Artifacts.** Those belong to the account on Anthropic's servers.
- **Connector logins** (Google Drive, Slack, etc.). Connect them again in the new account.
- Sessions whose conversation file was already deleted (Claude Code cleans up old conversations after about 30 days by default). The tool lists these and skips them.

**Safety rules built in:**
- It refuses to change anything while the Claude app is running.
- It only adds files. It never deletes or overwrites existing sessions in the new account.
- It never reads your sign-in tokens, passwords, or cookies, and never prints conversation text.
- No internet access, no telemetry.

## Step by step (Windows)

You need the file `claude-session-transfer.ps1` from this repo. Put it in a folder, for example `Downloads`.

1. **Sign in with the new email** in the Claude desktop app.
2. **Open the Code tab once** (so the app creates the new account's folder).
3. **Quit Claude completely.** Use the menu's Quit, then check the system tray (near the clock). If you see a Claude icon there, right-click it and choose Quit.
4. Open **PowerShell** (Start menu → type `PowerShell`) and go to the folder with the script:

   ```powershell
   cd $HOME\Downloads
   ```

5. **See your accounts:**

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 list
   ```

   You'll see each account with its number of sessions and a few recent titles. The old account has your sessions. The new account is usually marked **likely current**. Each one shows a short ID next to "Use it as", for example `1a2b3c4d/5e6f7a8b`. Use those IDs in place of OLDID and NEWID below.

   If an account says "no workspace folder yet", sign in with it, start one new session in the Code tab, quit Claude, and run `list` again.

6. **Preview the transfer** (this changes nothing):

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 transfer --from OLDID --to NEWID
   ```

   Read the list: **Will copy** and **Will skip** (with a reason for each).

7. **Do it for real** by adding `--apply`:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 transfer --from OLDID --to NEWID --apply
   ```

   It makes a backup first and tells you where it saved it.

8. **Open Claude again** and look at the Code tab sidebar.

## Moving to a brand-new email

Use this if you are switching to an email you have **never used with Claude before**, for example a new Gmail.

**A. If the email has no Claude account yet, create one first.**
The tool cannot create accounts. Sign up at claude.ai (or in the Claude app) with the new email, and make sure the account's plan includes Claude Code (the Code tab). Check with whoever manages your Claude plan if you're unsure.

**B. Make the app create a folder for the new account.**
1. In the Claude desktop app, sign out, then sign in with the new email. Finish any setup screens.
2. Go to the **Code** tab and start **one** new session in any folder. Type something like `hi` and wait for the reply. (Just opening the tab may not be enough; a short session makes sure the folder exists.)
3. Quit Claude completely (menu Quit, and the tray icon near the clock).

**C. Find the two account IDs.**

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 list
```

- **From** (OLDID): the account with lots of sessions and titles you recognise.
- **To** (NEWID): the new account, with just the 1 session you made in step B. It is usually marked **likely current**.

If you see "no workspace folder yet" for the new account, repeat step B.

**D. Preview, try one project, then copy everything.**

Preview (changes nothing):

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 transfer --from OLDID --to NEWID --groups
```

Try one small project first:

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 transfer --from OLDID --to NEWID --only "C:\path\to\small\project" --apply
```

Open Claude (still signed in with the new email), check that the session shows up in the Code tab, opens, and accepts a message. Then quit Claude completely again. If it looks wrong, run `undo` (see below) and stop.

If it looks right, copy the rest (the project you already copied is skipped automatically):

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 transfer --from OLDID --to NEWID --groups --apply
```

Add `--archived` if you also want your archived sessions.

**E. Open Claude** and check the Code tab sidebar.

**What comes with you:** Code-tab sessions and their conversations, custom sidebar groups (with `--groups`), pinned sessions (usually), and everything that is already a file on your PC: project folders, CLAUDE.md files, Claude Code settings, memory and skills.

**What stays with the old email:** claude.ai chats, Projects and Artifacts, cloud (☁️) sessions, connector logins (reconnect them in the new account), and account-level scheduled tasks and plugins. Your old account keeps all its sessions: the tool only copies, so you can sign back in to the old email at any time.

## Optional extras

For the `transfer` command:

- `--archived` also copies archived sessions.
- `--only "C:\path\to\project"` copies only one project's sessions.
- `--groups` also copies your custom sidebar groups.
- `--keep-account-fields` copies sessions exactly as they are (see "Connector settings" below).

## Undo

Quit Claude completely, then run:

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 undo
```

This removes exactly the files the last transfer added (and takes back its changes to the archive list and sidebar groups). It does not touch anything else. Your backup zips stay in `%USERPROFILE%\ClaudeSessionTransfer\backups`.

If you used `--groups`, a copy of the app's settings file is kept in `%USERPROFILE%\ClaudeSessionTransfer\runs` so undo can put it back exactly. That copy may contain private app settings, so don't share that folder.

## Backup only

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 backup
```

## Moving to a different computer (export / import)

On the old computer:

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 export --from OLDID --out my-sessions.zip
```

The zip contains your full conversations, so treat it like a private document.

On the new computer: sign in, open the Code tab once, quit Claude, copy the zip over, then preview and apply:

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 import --file my-sessions.zip --to NEWID
```

```powershell
powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 import --file my-sessions.zip --to NEWID --apply
```

If your username is different, the tool changes the folder paths for you and says so. If your projects live somewhere else, add `--map OLD=NEW`, for example `--map C:\Users\alice\code=D:\code`.

## macOS and Linux (Python version)

`claude_session_transfer.py` has the same commands and rules. It needs Python 3.8 or newer and nothing else:

```powershell
python claude_session_transfer.py list
```

On macOS use `python3` in Terminal. The macOS folder layout comes from community reports and **has not been tested on a real Mac yet**. Run `list` and the dry run first and check the output.

## Connector settings (why they are reset)

Each session card stores a snapshot of the old account's connectors (`enabledMcpTools`, `remoteMcpServersConfig`, `connectorKeyHolders`) and Remote Control links (`bridgeSessionIds`). Connector IDs are different for every account, so in the new account these point at nothing. By default the tool empties those fields in the copies, so the new account uses its own connectors when you continue a session. Everything else in the card is copied byte for byte. Use `--keep-account-fields` to copy the cards exactly as they are. Details are in [docs/FINDINGS.md](docs/FINDINGS.md).

## Troubleshooting

- **"The Claude desktop app is still running"**: quit it from the menu **and** the system tray, then try again. If it still says so, open Task Manager and end any "Claude" tasks.
- **"No account folder starts with ..."**: sign in with that account, open the Code tab once, quit Claude, and run `list` again.
- **"running scripts is disabled on this system"**: use the full command shown above, which starts with `powershell -ExecutionPolicy Bypass -File`.
- **A session shows up but opens empty, or isn't listed at all**: its conversation file may be gone. As a fallback you can still open any conversation that exists in a terminal: go to the project folder and run `claude --resume`.

  ```powershell
  cd C:\path\to\your\project
  ```

  ```powershell
  claude --resume
  ```

- **Something looks wrong after a transfer**: quit Claude and run `undo`. Your backup zip is also in `%USERPROFILE%\ClaudeSessionTransfer\backups`.

## For developers

- Tests use fake data only (`tests/fixtures`) and never touch real Claude folders.
- PowerShell: `Invoke-Pester .\tests` (Pester 3.4 or 5).
- Python: `python -m pytest tests`.
- CI runs both on Windows, and the Python tests on macOS.
- How the app stores sessions: [docs/FINDINGS.md](docs/FINDINGS.md).

Related upstream issues: anthropics/claude-code#48511 and anthropics/claude-code#74662.

## License

MIT. See [LICENSE](LICENSE).
