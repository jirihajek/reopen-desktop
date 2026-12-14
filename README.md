# desktop-restore

Brings your Windows desktop back after a restart: Claude Code sessions, Chrome windows and other apps, each in its
old position and on its old virtual desktop.

It saves a snapshot every 5 minutes and once more when Windows restarts, shuts down or signs you out. At the next
sign-in it lists what was open and lets you choose what to bring back.

## What comes back

| | How |
|---|---|
| Claude Code sessions | Each in its own Windows Terminal window, with `claude --resume` |
| Chrome windows | Chrome's own session restore, then each window is put back in place |
| File Explorer and FAR | Reopened in the same folder |
| Other desktop apps | Started again with the same arguments. Unsaved work and in-app state are up to the app |

Consoles, scripts and similar programs are listed but not ticked, because starting them again would repeat whatever
their command did.

Not covered: apps running as administrator, Microsoft Store apps, and Windows Terminal windows without a Claude Code
session. With File Explorer tabs, only one tab per window comes back.

## Requirements

- Windows PowerShell 5.1 (included in Windows)
- For Claude Code sessions: Windows Terminal, and `claude` on your `PATH`

| Windows version | Status |
|---|---|
| Windows 10, 2004 to 22H2 | Everything works; developed on 22H2 |
| Windows 11 | Not tested yet. Virtual desktops are switched off: windows open on the current desktop |

Windows has no public way to move another program's window to a different virtual desktop, so this uses an undocumented
interface that differs between Windows versions. Support for Windows 11 belongs in `VDesk.cs`; contributions are welcome.

Claude Code sessions are found through its internal files in `~/.claude/sessions`, so a Claude Code update can break that part.

## Install

Put the folder where it can stay, because the scheduled task and the startup shortcut point to it. Then run this in it:

```powershell
powershell -ExecutionPolicy Bypass -File .\desktop-restore.ps1 -Install
```

This adds, for your user only, a scheduled task (`DesktopRestore-Save`), a shortcut in your Startup folder, and a hidden
background process that saves at shutdown. Run it again if you move the folder.

## Use

Run these the same way as `-Install`:

| | |
|---|---|
| `-Save` | Take a snapshot now |
| `-Restore` | Ask, then restore the newest snapshot from before this sign-in |
| `-Restore -Latest` | The same with the newest snapshot of all |
| `-Restore -Snapshot <file>` | The same with a snapshot you choose |
| `-Restore -WhatIf` | Only list what would be restored |
| `-Restore -Yes` | Restore without asking; skips the unticked programs |

## What it stores

Everything stays on your computer, in `%LOCALAPPDATA%\DesktopRestore`: a log and the last 300 snapshots (about a day).

Snapshots hold window titles, folder paths, program paths and Claude Code session ids **as plain text**. Titles can
include the names of documents and web pages. Program arguments can contain passwords, so they are encrypted for your
Windows user, but `-WhatIf` and the restore window can show them.

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\desktop-restore.ps1 -Uninstall
```

Then delete `%LOCALAPPDATA%\DesktopRestore` to remove the snapshots and the log.

## License

[MIT](LICENSE)
