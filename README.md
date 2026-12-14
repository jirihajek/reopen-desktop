# Reopen Desktop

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

Not covered: apps running as administrator, Microsoft Store apps (on Windows 11 that includes Notepad), sessions in the
Claude desktop app, and Windows Terminal windows without a Claude Code session. With File Explorer tabs, only one tab
per window comes back. If Chrome already has a window open, its other windows are not reopened.

## Requirements

- Windows PowerShell 5.1 (included in Windows)
- For Claude Code sessions: Windows Terminal, and `claude` on your `PATH`

| Windows version | Status |
|---|---|
| Windows 10, 2004 to 22H2 | Supported; developed and tested on 22H2 only |
| Windows 11, 24H2 and later | Supported; tested on build 26300 (26H2) only |
| Windows 11, 21H2 to 23H2 | Not tested. Virtual desktops are switched off: windows open on the current desktop |

Windows has no public way to move another program's window to a different virtual desktop, so this uses an undocumented
interface that differs between Windows versions. If a Windows update changes it, windows still come back, but on the
current desktop. Support for other versions belongs in `VDesk.cs`; contributions are welcome.

Claude Code sessions are found through its internal files in `~/.claude/sessions`, so a Claude Code update can break that part.

## Install

You don't need administrator rights. Open PowerShell (press Start, type `powershell`, press Enter), paste this line and
press Enter:

```powershell
irm https://raw.githubusercontent.com/jirihajek/reopen-desktop/HEAD/install.ps1 | iex
```

Or without the command line:

1. [Download the ZIP](https://github.com/jirihajek/reopen-desktop/archive/HEAD.zip).
2. Right-click it and choose **Extract All**.
3. Open the extracted folder and double-click `Install.cmd`. If Windows warns about an unknown publisher, choose
   **More info** and **Run anyway**, or **Run**.

That's all. Saving starts right away, and you can delete the download.

**To try it**, restart Windows with a few windows open and choose what to bring back when it asks. Nothing opens in the
first 30 seconds after sign-in, to give Windows time to start.

**To update**, install again the same way. Your snapshots are kept.

The installer copies the program to `%LOCALAPPDATA%\ReopenDesktop` and adds, for your user only, two scheduled tasks
(`ReopenDesktop-Save` every 5 minutes, `ReopenDesktop-Login` at sign-in) and a hidden background process that saves at
shutdown. If Windows refuses the sign-in task, a shortcut in your Startup folder does its job; Windows 11 can take
minutes to start those.

If Windows cut Chrome off at shutdown, Chrome would only offer to restore its pages. To avoid that, the restore changes
the "crashed" mark in Chrome's `Preferences` file to "normal" before it starts Chrome.

## Use

Normally there is nothing to do: it asks at every sign-in. To run it yourself, paste this in PowerShell, with any option
from the table at the end:

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ReopenDesktop\app\reopen-desktop.ps1" -Restore -Latest
```

| Option | |
|---|---|
| `-Save` | Take a snapshot now |
| `-Restore` | Ask, then restore the newest snapshot from before this sign-in |
| `-Restore -Latest` | The same with the newest snapshot of all |
| `-Restore -Snapshot <file>` | The same with a snapshot you choose |
| `-Restore -WhatIf` | Only list what would be restored |
| `-Restore -Yes` | Restore without asking; skips the unticked programs |

If something doesn't come back, the reason is usually in `%LOCALAPPDATA%\ReopenDesktop\reopen-desktop.log`. Please
[open an issue](https://github.com/jirihajek/reopen-desktop/issues) with the lines from it, but first remove any names
and folders you don't want to share.

## What it stores

Everything stays on your computer, in `%LOCALAPPDATA%\ReopenDesktop`: a log and the last 300 snapshots (about a day).

Snapshots hold window titles, folder paths, program paths and Claude Code session ids **as plain text**. Titles can
include the names of documents and web pages. Program arguments can contain passwords, so they are encrypted for your
Windows user, but `-WhatIf` and the restore window can show them.

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ReopenDesktop\app\reopen-desktop.ps1" -Uninstall
```

Then delete `%LOCALAPPDATA%\ReopenDesktop` to remove the snapshots and the log.

## License

[MIT](LICENSE)
