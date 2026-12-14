<#
.SYNOPSIS
  Saves and restores Chrome windows, Claude Code sessions (in Windows Terminal), FAR and File Explorer folders and
  other desktop apps across a Windows restart, including each window's virtual desktop and position.
  Not covered: apps running as administrator, Windows Store apps, and other Windows Terminal windows.

.EXAMPLE
  reopen-desktop.ps1 -Save                 # take a snapshot now (a scheduled task does this every 5 minutes)
  reopen-desktop.ps1 -Restore              # ask, then restore the newest snapshot from before this sign-in
  reopen-desktop.ps1 -Restore -Latest      # the same with the newest snapshot, even one taken after sign-in
  reopen-desktop.ps1 -Restore -Yes         # restore without asking
  reopen-desktop.ps1 -Restore -WhatIf      # list what would be restored
  reopen-desktop.ps1 -Watch                # stay running and save when Windows restarts, shuts down or signs out
  reopen-desktop.ps1 -Login                # what runs at sign-in: -Restore in the background, then -Watch
  reopen-desktop.ps1 -Install / -Uninstall # set up (or update) / remove all of the above
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Save, [switch]$Restore, [switch]$Latest, [string]$Snapshot, [switch]$Yes, [string]$Reason = 'scheduled',
    [switch]$Watch, [switch]$Login, [switch]$Install, [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'

$Root      = Join-Path $env:LOCALAPPDATA 'ReopenDesktop'
$AppDir    = Join-Path $Root 'app'     # -Install copies the program here
$SnapDir   = Join-Path $Root 'snapshots'
$LogFile   = Join-Path $Root 'reopen-desktop.log'
$KeepSnaps = 300                       # about a day of 5-minute snapshots
$Chrome    = $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA | Where-Object { $_ } |
                 ForEach-Object { "$_\Google\Chrome\Application\chrome.exe" } | Where-Object { Test-Path $_ } | Select-Object -First 1
$NoDesktops = 'This Windows version is not supported for virtual desktops (only Windows 10 2004-22H2 and Windows 11 24H2 or later are); windows will open on the current desktop.'
$TaskName  = 'ReopenDesktop-Save'
$LoginTask = 'ReopenDesktop-Login'
$Marker    = Join-Path $Root 'last-restored.txt'   # name of the last snapshot restored or declined
$RestoringName = 'Local\ReopenDesktopRestoring'  # this mutex exists while a restore is asking or running
$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'ReopenDesktop.lnk'
New-Item -ItemType Directory -Force $SnapDir -WhatIf:$false | Out-Null

function Write-Log([string]$msg) {
    $line = "{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $msg
    Add-Content -Path $LogFile -Value $line -Encoding utf8 -WhatIf:$false
    if (Test-Path $LogFile) {
        $lines = Get-Content $LogFile
        if ($lines.Count -gt 2000) { $lines | Select-Object -Last 1000 | Set-Content $LogFile -Encoding utf8 }
    }
    Write-Verbose $line
}

# Compile the helper once into a DLL; recompile when VDesk.cs changes.
function Import-VDesk {
    if ('ReopenDesktop.VD' -as [type]) { return }
    # Leftovers from recompiles while a running watcher held VDesk.dll; locked ones stay until it exits.
    Get-ChildItem $Root -Filter 'VDesk-*.dll' | Remove-Item -ErrorAction SilentlyContinue
    $src = Join-Path $PSScriptRoot 'VDesk.cs'
    $dll = Join-Path $Root 'VDesk.dll'
    if (-not (Test-Path $dll) -or (Get-Item $dll).LastWriteTime -lt (Get-Item $src).LastWriteTime) {
        # Compile to a new name: a loaded DLL can be locked by a running save.
        $dll = Join-Path $Root ("VDesk-{0:yyyyMMddHHmmss}.dll" -f (Get-Date))
        Add-Type -Path $src -OutputAssembly $dll -OutputType Library -ReferencedAssemblies System.Windows.Forms
        # Fails while a watcher has the old one loaded (-ErrorAction doesn't cover that); the new name works until then.
        try { Copy-Item $dll (Join-Path $Root 'VDesk.dll') -Force } catch { }
    }
    Add-Type -Path $dll
}

# Main Chrome browser processes, leaving out Playwright/automation instances with their own profile dir.
# Only this sign-in's: after a sign-out, Chrome of the old session can still be closing.
function Get-ChromeBrowserPids([switch]$OtherSessions) {
    $mine = (Get-Process -Id $PID).SessionId
    @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" |
        Where-Object { ($_.SessionId -ne $mine) -eq [bool]$OtherSessions } |
        Where-Object { $_.CommandLine -and $_.CommandLine -notmatch '--type=|--user-data-dir|--remote-debugging' } |
        ForEach-Object { [int]$_.ProcessId })
}

function Get-ChromeWindows { @([ReopenDesktop.VD]::Windows((Get-ChromeBrowserPids)) | Where-Object Class -eq 'Chrome_WidgetWin_1') }

# When Windows cuts Chrome off at sign-out, Chrome counts that as a crash: it then ignores --restore-last-session
# and only offers "Restore pages?". Marks the last exit as normal. Only while Chrome is closed; it rewrites the file.
function Clear-ChromeCrashFlag([string]$userData = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data')) {
    $state = (Get-Content (Join-Path $userData 'Local State') -Raw -Encoding UTF8 | ConvertFrom-Json).profile
    $names = @(@($state.last_active_profiles) + $state.last_used | Where-Object { $_ } | Select-Object -Unique)
    if (-not $names) { $names = @('Default') }
    $bytes = [Text.Encoding]::GetEncoding(28591)       # one character per byte, so the rest of the file stays as it is
    foreach ($name in $names) {
        $file = Join-Path $userData "$name\Preferences"
        if (-not (Test-Path -LiteralPath $file)) { continue }
        $text = [IO.File]::ReadAllText($file, $bytes)
        $new = $text -replace '("exit_type"\s*:\s*)"Crashed"', '$1"Normal"'
        if ($new -ceq $text) { continue }
        [IO.File]::WriteAllText("$file.reopen", $new, $bytes)
        [IO.File]::Replace("$file.reopen", $file, [NullString]::Value)
        Write-Log "restore: Chrome ($name) was cut off last time, told it to restore anyway"
    }
}

function Get-WtPids { @(Get-Process WindowsTerminal -ErrorAction SilentlyContinue | ForEach-Object Id) }

function Get-WindowState($w) {
    [ordered]@{ title = $w.Title; desktop = $w.Desktop; showCmd = $w.ShowCmd; restoreMax = $w.RestoreMax
                rect = @($w.Left, $w.Top, $w.Right, $w.Bottom) }
}

# Sessions of the Claude desktop app are left out: they belong to that app, not to a terminal.
function Get-LiveClaudeSessions {
    $claudePids = @(Get-Process claude -ErrorAction SilentlyContinue | ForEach-Object Id)
    foreach ($f in Get-ChildItem (Join-Path $env:USERPROFILE '.claude\sessions\*.json') -ErrorAction SilentlyContinue) {
        try { $s = Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
        if ($s.kind -eq 'interactive' -and $s.entrypoint -ne 'claude-desktop' -and $claudePids -contains $s.pid) { $s }
    }
}

# True until the restore offered at sign-in is answered and done. Saving before that would make a nearly
# empty snapshot the newest one, and the next sign-in would offer that instead.
function Test-RestorePending {
    $m = $null
    if ([System.Threading.Mutex]::TryOpenExisting($RestoringName, [ref]$m)) { $m.Dispose(); return $true }
    # Right after sign-in the restore may not have started yet.
    if (((Get-Date) - [ReopenDesktop.VD]::SignInTime()).TotalMinutes -ge 3) { return $false }
    $file = Select-Snapshot
    [bool]$file -and -not (Test-Answered $file)
}

function Test-Answered($file) { (Test-Path $Marker) -and (Get-Content $Marker) -eq $file.Name }

# Programs whose command line may repeat whatever it did; offered unticked, and skipped by -Yes.
$CommandHosts = 'cmd', 'powershell', 'pwsh', 'python', 'pythonw', 'py', 'pyw', 'node', 'java', 'javaw', 'wscript', 'cscript',
                'mshta', 'bash', 'sh', 'mintty', 'wsl', 'conhost', 'rundll32', 'msiexec'

# Open File Explorer windows: hwnd -> folder. Special folders come as ::{GUID}.
function Get-ExplorerFolders {
    $map = @{}
    foreach ($w in @((New-Object -ComObject Shell.Application).Windows())) {
        try { $path = $w.Document.Folder.Self.Path; if ($path) { $map[[long]$w.HWND] = $path } } catch { }
    }
    $map
}

# Class names can end in a per-run id, e.g. "WindowsForms10.Window.8.app.0.2a1fed" or "HwndWrapper[...]".
function Get-ClassStem([string]$class) { [regex]::Match($class, '^[A-Za-z_]*').Value }

# A trailing backslash would escape the closing quote.
function Format-PathArgument([string]$path) { '"' + ($path -replace '\\$', '\\') + '"' }

# Command lines can hold passwords, so snapshots keep them encrypted for this Windows user (DPAPI).
function Protect-Text([string]$text) {
    if (-not $text) { return '' }
    Add-Type -AssemblyName System.Security
    [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($text), $null, 'CurrentUser'))
}
function Unprotect-Text([string]$text) {
    if (-not $text) { return '' }
    Add-Type -AssemblyName System.Security
    [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($text), $null, 'CurrentUser'))
}

# Windows of everything except Chrome and Windows Terminal. Windows with the same "group" come back together.
function Get-AppWindows {
    $procs = @{}
    foreach ($p in Get-CimInstance Win32_Process) { $procs[[int]$p.ProcessId] = $p }
    $folders = $null
    foreach ($w in [ReopenDesktop.VD]::Windows([int[]]@($procs.Keys))) {
        $p = $procs[$w.Pid]; $exe = $p.ExecutablePath
        if (-not $exe -or $w.Pid -eq $PID) { continue }     # no path: runs as administrator
        $name = [IO.Path]::GetFileNameWithoutExtension($exe)
        if ($name -in 'chrome', 'WindowsTerminal' -or $exe -match '\\(WindowsApps|SystemApps)\\' -or
            $w.Class -in 'ApplicationFrameWindow', 'Windows.UI.Core.CoreWindow' -or
            $p.CommandLine -match '--remote-debugging|--enable-automation|reopen-desktop\.ps1' -or
            $w.Right -le $w.Left -or $w.Bottom -le $w.Top -or -not [ReopenDesktop.VD]::IsAppWindow($w.Hwnd)) { continue }

        $e = [ordered]@{ kind = 'app'; group = "$($w.Pid)"; name = $name; exe = $exe; args = ''; folder = ''; risky = $false
                         class = Get-ClassStem $w.Class; window = Get-WindowState $w }
        if ($name -eq 'explorer') {
            if ($w.Class -ne 'CabinetWClass') { continue }  # the desktop itself
            if ($null -eq $folders) { $folders = Get-ExplorerFolders }
            if (-not $folders.ContainsKey($w.Hwnd)) { continue }
            $e.kind = 'explorer'; $e.group = "explorer-$($w.Hwnd)"; $e.folder = $folders[$w.Hwnd]
        }
        elseif ($name -eq 'Far') {
            # The title shows the active panel's folder: "{C:\projs} - Far 3.0...."
            $e.kind = 'far'
            if ($w.Title -match '\{(.+)\} - Far') { $e.folder = $Matches[1] }
        }
        else {
            $cmd = "$($p.CommandLine)".Trim()
            $e.args = if ($cmd.StartsWith($exe, 'OrdinalIgnoreCase')) { $cmd.Substring($exe.Length).Trim() }
                      else { ($cmd -replace '^("[^"]*"|\S+)\s*', '') }
            # These would start it in the tray, with no window.
            $e.args = ($e.args -replace '(?<=^|\s)(--start-inactive|--start-minimized|--minimized|--background|/background|-silent|-autostart|--autostart|-os-autostart)(?=\s|$)', '').Trim()
            $e.risky = $name -in $CommandHosts -or $w.Class -eq 'ConsoleWindowClass' -or
                       $exe.StartsWith([IO.Path]::GetTempPath(), 'OrdinalIgnoreCase')
            $e.protectedArgs = Protect-Text $e.args
            $e.Remove('args')
        }
        $e
    }
}

function Invoke-Save {
    Import-VDesk
    if (Test-RestorePending) { Write-Log "save ($Reason): skipped, a restore is waiting or running"; return }
    [ReopenDesktop.VD]::Reset()
    $wtWindows = @{}
    foreach ($w in [ReopenDesktop.VD]::Windows((Get-WtPids))) { $wtWindows[$w.Hwnd] = $w }

    $sessions = foreach ($s in Get-LiveClaudeSessions) {
        $hwnd = [ReopenDesktop.VD]::TerminalWindowOf($s.pid)
        $entry = [ordered]@{ sessionId = $s.sessionId; cwd = $s.cwd; name = $s.name }
        if ($wtWindows.ContainsKey($hwnd)) { $entry.window = Get-WindowState $wtWindows[$hwnd] }
        $entry
    }
    $chrome = foreach ($w in [ReopenDesktop.VD]::Windows((Get-ChromeBrowserPids))) {
        if ($w.Class -eq 'Chrome_WidgetWin_1') { Get-WindowState $w }
    }
    # Never let an odd app cost the Chrome and Claude part of the snapshot.
    $apps = try { Get-AppWindows } catch { Write-Log "save: other apps failed: $($_.Exception.Message)" }
    $sessions = @($sessions); $chrome = @($chrome); $apps = @($apps | Where-Object { $_ })
    if ($sessions.Count -eq 0 -and $chrome.Count -eq 0 -and $apps.Count -eq 0) {
        Write-Log 'save: nothing to save, keeping previous snapshots'
        return
    }
    $snap = [ordered]@{
        time = (Get-Date).ToString('o'); desktops = [ReopenDesktop.VD]::DesktopCount()
        claude = $sessions; chrome = $chrome; apps = $apps
    }
    $file = Join-Path $SnapDir ("snap-{0:yyyyMMdd-HHmmss}.json" -f (Get-Date))
    $snap | ConvertTo-Json -Depth 6 | Set-Content $file -Encoding utf8
    Get-ChildItem $SnapDir -Filter 'snap-*.json' | Sort-Object Name -Descending |
        Select-Object -Skip $KeepSnaps | Remove-Item -Force
    Write-Log "save ($Reason): $($sessions.Count) Claude sessions, $($chrome.Count) Chrome windows, $($apps.Count) other windows -> $(Split-Path $file -Leaf)"
}

# Waits until a new window appears for the given processes; returns it or $null.
function Wait-NewWindow([scriptblock]$getPids, [long[]]$known, [int]$timeoutSec = 20) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $new = [ReopenDesktop.VD]::Windows((& $getPids)) | Where-Object { $known -notcontains $_.Hwnd } | Select-Object -First 1
        if ($new) { return $new }
    }
    $null
}

function Set-WindowState([long]$hwnd, $state) {
    if ($null -eq $state) { return }
    $h = [IntPtr]$hwnd
    $r = $state.rect
    [ReopenDesktop.VD]::Place($h, $r[0], $r[1], $r[2], $r[3], $state.showCmd, [bool]$state.restoreMax)
    if ($state.desktop -ge 0) { [void][ReopenDesktop.VD]::MoveToDesktop($h, $state.desktop) }
}

function Select-Snapshot {
    if ($Snapshot) { return Get-Item $Snapshot }
    $snaps = Get-ChildItem $SnapDir -Filter 'snap-*.json' | Sort-Object Name -Descending
    if ($Latest) { return $snaps | Select-Object -First 1 }
    Import-VDesk
    $signIn = [ReopenDesktop.VD]::SignInTime()
    $snaps | Where-Object { $_.LastWriteTime -lt $signIn } | Select-Object -First 1
}

# Right after sign-in, give Explorer and the virtual-desktop service time to start.
function Wait-ShellReady {
    $signIn = [ReopenDesktop.VD]::SignInTime()
    $deadline = (Get-Date).AddMinutes(2)
    while ((Get-Date) -lt $deadline -and
           (-not (Get-Process explorer -ErrorAction SilentlyContinue) -or ((Get-Date) - $signIn).TotalSeconds -lt 30)) {
        Start-Sleep 2
    }
}

# Lists what the snapshot holds; returns @{ claude = <chosen sessions>; chrome = <bool>; apps = <chosen windows> }, or $null for "Not now".
function Show-RestoreDialog($snap, $file) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $claude = @($snap.claude); $chrome = @($snap.chrome); $apps = @($snap.apps)
    $live = @(Get-LiveClaudeSessions | ForEach-Object sessionId)

    $form = New-Object System.Windows.Forms.Form -Property @{
        Text = 'Restore desktop'; StartPosition = 'CenterScreen'; Size = New-Object System.Drawing.Size(820, 560)
        TopMost = $true; Font = New-Object System.Drawing.Font('Segoe UI', 9.5); MinimizeBox = $false }

    $list = New-Object System.Windows.Forms.ListView -Property @{
        View = 'Details'; CheckBoxes = $true; FullRowSelect = $true; Dock = 'Fill'; HeaderStyle = 'Nonclickable' }
    [void]$list.Columns.Add('Window', 470); [void]$list.Columns.Add('Desktop', 70); [void]$list.Columns.Add('Folder', 240)
    $gClaude = New-Object System.Windows.Forms.ListViewGroup("Claude Code: $($claude.Count) sessions, each in its own terminal window")
    $gChrome = New-Object System.Windows.Forms.ListViewGroup("Chrome: $($chrome.Count) windows (they come back together)")
    $gApps = New-Object System.Windows.Forms.ListViewGroup("Other apps: $($apps.Count) windows (unticked ones would run a command again)")
    $list.Groups.AddRange(@($gClaude, $gChrome, $gApps))
    $desk = { param($d) if ($null -ne $d -and $d -ge 0) { "$($d + 1)" } else { '?' } }
    foreach ($s in $claude) {
        $running = $live -contains $s.sessionId
        $name = if ($running) { "$($s.name)  (already running)" } else { $s.name }
        $item = New-Object System.Windows.Forms.ListViewItem($name, $gClaude)
        [void]$item.SubItems.Add((& $desk $s.window.desktop)); [void]$item.SubItems.Add($s.cwd)
        $item.Tag = $s; $item.Checked = -not $running
        [void]$list.Items.Add($item)
    }
    foreach ($c in $chrome) {
        $item = New-Object System.Windows.Forms.ListViewItem(($c.title -replace ' - Google Chrome$', ''), $gChrome)
        [void]$item.SubItems.Add((& $desk $c.desktop)); [void]$item.SubItems.Add('')
        $item.Name = 'chrome'; $item.Checked = $true
        [void]$list.Items.Add($item)
    }
    foreach ($a in $apps) {
        $text = if ($a.kind -eq 'app') { "$($a.name): $($a.window.title)" } else { @{ far = 'FAR'; explorer = 'File Explorer' }[$a.kind] + ": $($a.window.title)" }
        $item = New-Object System.Windows.Forms.ListViewItem($text, $gApps)
        [void]$item.SubItems.Add((& $desk $a.window.desktop))
        [void]$item.SubItems.Add($(if ($a.folder) { $a.folder } elseif ($a.risky) { $a.args } else { '' }))
        $item.Name = "app-$($a.group)"; $item.Tag = $a; $item.Checked = -not $a.risky
        [void]$list.Items.Add($item)
    }
    # Windows of one program start come back together, so their rows are ticked and unticked together.
    $script:syncing = $false
    $list.add_ItemChecked({ param($sender, $e)
        if ($script:syncing -or -not $e.Item.Name) { return }
        $script:syncing = $true
        foreach ($i in $sender.Items) { if ($i.Name -eq $e.Item.Name) { $i.Checked = $e.Item.Checked } }
        $script:syncing = $false })

    $taken = [datetime]::Parse($snap.time).ToString('dddd d. M. HH:mm')
    $header = New-Object System.Windows.Forms.Label -Property @{
        Dock = 'Top'; Height = 48; Padding = New-Object System.Windows.Forms.Padding(10, 8, 10, 0)
        Text = "Snapshot from $taken. Restore these windows? Untick anything you don't want back." }
    $buttons = New-Object System.Windows.Forms.FlowLayoutPanel -Property @{
        Dock = 'Bottom'; Height = 48; FlowDirection = 'RightToLeft'; Padding = New-Object System.Windows.Forms.Padding(8) }
    $ok = New-Object System.Windows.Forms.Button -Property @{ Text = 'Restore'; DialogResult = 'OK'; Width = 110; Height = 30 }
    $no = New-Object System.Windows.Forms.Button -Property @{ Text = 'Not now'; DialogResult = 'Cancel'; Width = 110; Height = 30 }
    $buttons.Controls.AddRange(@($ok, $no))
    $form.Controls.AddRange(@($list, $header, $buttons))   # Fill first, so the edges dock around it
    $form.AcceptButton = $ok; $form.CancelButton = $no
    $form.add_Shown({ [ReopenDesktop.VD]::ForceShow($form.Handle); $form.Activate(); $ok.Focus() })

    Import-VDesk
    if ($form.ShowDialog() -ne 'OK') { return $null }
    $checked = @($list.Items | Where-Object Checked)
    @{ claude = @($checked | Where-Object { -not $_.Name } | ForEach-Object Tag)
       chrome = [bool]($checked | Where-Object { $_.Name -eq 'chrome' })
       apps = @($checked | Where-Object { $_.Name -like 'app-*' } | ForEach-Object Tag) }
}

# Stays running with a hidden window; saves when Windows asks to end the session.
function Start-Watcher {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\ReopenDesktopWatcher')
    if (-not $mutex.WaitOne(0)) { Write-Log 'watch: already running'; return }
    Add-Type -AssemblyName System.Windows.Forms
    Import-VDesk
    # The save runs in this process, in a second runspace with its own thread (see ShutdownWatcher).
    $script:saveRunspace = [runspacefactory]::CreateRunspace()
    $script:saveRunspace.ApartmentState = 'MTA'
    $script:saveRunspace.Open()
    $script:watcher = New-Object ReopenDesktop.ShutdownWatcher
    $script:watcher.Log = [Action[string]]{ param($m) Write-Log $m }
    $script:watcher.Save = [Action]{
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $ps = [powershell]::Create()
        $ps.Runspace = $script:saveRunspace
        [void]$ps.AddCommand($PSCommandPath).AddParameter('Save').AddParameter('Reason', 'shutdown')
        $run = $ps.BeginInvoke()
        if (-not $run.AsyncWaitHandle.WaitOne(30000)) { Write-Log 'watch: save timed out'; return }
        [void]$ps.EndInvoke($run)     # throws if the save failed; ShutdownWatcher logs it
        Write-Log "watch: save finished in $($sw.ElapsedMilliseconds) ms"
    }
    Write-Log "watch: started (pid $PID)"
    [System.Windows.Forms.Application]::Run()
    $mutex.ReleaseMutex()
}

function Stop-Watcher {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'reopen-desktop\.ps1.*-(Watch|Login)' } |
        ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force
            Wait-Process -Id $_.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
            Write-Host "Stopped the running watcher (pid $($_.ProcessId))."
        }
}

function Invoke-Restore {
    $file = Select-Snapshot
    if (-not $file) { Write-Log 'restore: no snapshot from before this sign-in'; Write-Warning 'No snapshot to restore.'; return }
    $snap = Get-Content $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    $snap | Add-Member -Force apps @($snap.apps | Where-Object { $_ })     # older snapshots have none
    foreach ($a in $snap.apps) {
        if ($null -eq $a.protectedArgs) { continue }        # FAR, File Explorer, and older snapshots with plain args
        $text = try { Unprotect-Text $a.protectedArgs } catch { Write-Log "restore: can't read the arguments of $($a.name), starting it without"; '' }
        $a | Add-Member -Force args $text
    }
    if (-not $Snapshot -and -not $Latest -and (Test-Answered $file)) {
        Write-Log "restore: $($file.Name) was already restored"; return
    }
    Write-Log "restore: from $($file.Name) ($(@($snap.claude).Count) Claude sessions, $(@($snap.chrome).Count) Chrome windows, $($snap.apps.Count) other windows)"

    if ($WhatIfPreference) {
        foreach ($s in $snap.claude) { "Claude  desktop $($s.window.desktop + 1)  $($s.name)  [$($s.cwd)]  --resume $($s.sessionId)" }
        foreach ($c in $snap.chrome) { "Chrome  desktop $($c.desktop + 1)  $($c.title)" }
        foreach ($a in $snap.apps) { "App     desktop $($a.window.desktop + 1)  $($a.window.title)  $($a.exe) $($a.args)$($a.folder)$(if ($a.risky) { '  (only if ticked)' })" }
        return
    }
    $restoring = New-Object System.Threading.Mutex($false, $RestoringName)
    try { Restore-Snapshot $snap $file } finally { $restoring.Dispose() }
}

function Restore-Snapshot($snap, $file) {
    if (-not $Yes) {
        $choice = Show-RestoreDialog $snap $file
        if (-not $choice) { Write-Log 'restore: skipped by user'; Set-Content $Marker $file.Name; return }
        $snap.claude = @($choice.claude)
        if (-not $choice.chrome) { $snap.chrome = @() }
        $snap.apps = @($choice.apps)
        Write-Log "restore: user chose $($snap.claude.Count) Claude sessions, Chrome: $($choice.chrome), $($snap.apps.Count) other windows"
    }
    else { $snap.apps = @($snap.apps | Where-Object { -not $_.risky }) }
    Import-VDesk
    Wait-ShellReady
    if (-not [ReopenDesktop.VD]::DesktopsSupported) { Write-Log "restore: $NoDesktops" }
    [ReopenDesktop.VD]::EnsureDesktops([int]$snap.desktops)

    # Chrome first: it takes the longest to bring its windows back.
    $chromeWanted = @($snap.chrome).Count -gt 0
    # Asks for windows, not processes: Chrome can also run in the background without any.
    if ($chromeWanted -and (Get-ChromeWindows).Count -eq 0) {
        try {
            if (-not $Chrome) { throw 'chrome.exe not found' }
            # Chrome of the old session still holds the profile until it has closed.
            $deadline = (Get-Date).AddSeconds(20)
            while ((Get-Date) -lt $deadline -and (Get-ChromeBrowserPids -OtherSessions).Count) { Start-Sleep 1 }
            if (-not (Get-ChromeBrowserPids) -and -not (Get-ChromeBrowserPids -OtherSessions)) {
                try { Clear-ChromeCrashFlag } catch { Write-Log "restore: could not check how Chrome last closed: $($_.Exception.Message)" }
            }
            Start-Process $Chrome -ArgumentList '--restore-last-session'
            Write-Log 'restore: started Chrome with --restore-last-session'
        }
        catch { $chromeWanted = $false; Write-Log "restore: could not start Chrome: $($_.Exception.Message)" }
    }

    # Claude Code sessions, one Windows Terminal window each.
    $live = @(Get-LiveClaudeSessions | ForEach-Object sessionId)
    foreach ($s in $snap.claude) {
        if ($live -contains $s.sessionId) { Write-Log "restore: $($s.name) is already running"; continue }
        if (-not (Test-Path $s.cwd)) { Write-Log "restore: folder missing for $($s.name): $($s.cwd)"; continue }
        $known = @([ReopenDesktop.VD]::Windows((Get-WtPids)) | ForEach-Object Hwnd)
        try { Start-Process wt.exe -ArgumentList "-w new -d `"$($s.cwd)`" cmd /k claude --resume $($s.sessionId)" }
        catch { Write-Log "restore: could not start Windows Terminal for $($s.name): $($_.Exception.Message)"; continue }
        $w = Wait-NewWindow { Get-WtPids } $known
        if ($w) { Set-WindowState $w.Hwnd $s.window; Write-Log "restore: Claude $($s.name) -> desktop $($s.window.desktop + 1)" }
        else { Write-Log "restore: no window appeared for Claude $($s.name)" }
    }

    if ($chromeWanted) { Restore-ChromeWindows @($snap.chrome) }
    if ($snap.apps.Count) { Restore-Apps $snap.apps }
    Set-Content $Marker $file.Name
    Write-Log 'restore: done'
}

function Restore-ChromeWindows($saved) {
    # Wait until Chrome's window count stops changing (or it has them all).
    $deadline = (Get-Date).AddSeconds(90); $last = -1; $stableSince = Get-Date
    while ((Get-Date) -lt $deadline) {
        $cur = Get-ChromeWindows
        if ($cur.Count -ne $last) { $last = $cur.Count; $stableSince = Get-Date }
        if ($cur.Count -ge $saved.Count -or ($cur.Count -gt 0 -and ((Get-Date) - $stableSince).TotalSeconds -ge 10)) { break }
        Start-Sleep 1
    }
    Start-Sleep 3   # let titles settle as tabs load
    $n = Set-MatchingWindows (Get-ChromeWindows) $saved
    Write-Log "restore: placed $n of $($saved.Count) Chrome windows"
}

# Puts open windows where the saved ones were, pairing them up; returns how many it placed.
function Set-MatchingWindows($open, $saved) {
    $cur = [System.Collections.ArrayList]@($open)
    $todo = [System.Collections.ArrayList]@($saved)

    # 1) Same title (the active tab is restored, so its title usually matches).
    foreach ($s in @($todo)) {
        $m = $cur | Where-Object { $_.Title -eq $s.title } | Select-Object -First 1
        if ($m) { Set-WindowState $m.Hwnd $s; $cur.Remove($m); $todo.Remove($s) }
    }
    # 2) The rest by nearest saved position. Chrome and many apps restore window bounds, so this is usually exact.
    foreach ($s in @($todo)) {
        if ($cur.Count -eq 0) { break }
        $m = $cur | Sort-Object { [math]::Abs($_.Left - $s.rect[0]) + [math]::Abs($_.Top - $s.rect[1]) +
                                  [math]::Abs($_.Right - $s.rect[2]) + [math]::Abs($_.Bottom - $s.rect[3]) } | Select-Object -First 1
        Set-WindowState $m.Hwnd $s; $cur.Remove($m); $todo.Remove($s)
    }
    $saved.Count - $todo.Count
}

# Start-Process without the execution policy this script was started with, which the new program would inherit.
function Start-App([string]$exe, [string]$arguments) {
    $policy = $env:PSExecutionPolicyPreference; $env:PSExecutionPolicyPreference = $null
    try {
        $p = @{ FilePath = $exe; PassThru = $true; WorkingDirectory = $env:USERPROFILE }
        if ($arguments) { $p.ArgumentList = $arguments }
        Start-Process @p
    }
    finally { $env:PSExecutionPolicyPreference = $policy }
}

# Some apps (Discord, Slack...) move to a new app-<version> folder with each update.
function Resolve-Exe([string]$exe) {
    if ($exe -match '^(.+)\\app-[^\\]+\\([^\\]+)$') {
        $new = Get-ChildItem (Join-Path $Matches[1] "app-*\$($Matches[2])") -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
        if ($new) { return $new.FullName }
    }
    $exe
}

function Get-ExePids([string]$exe) {
    @(Get-Process ([IO.Path]::GetFileNameWithoutExtension($exe)) -ErrorAction SilentlyContinue | Where-Object Path -eq $exe | ForEach-Object Id)
}

function Restore-ExplorerWindow($a) {
    $taken = $script:usedWindows
    $hwnd = (Get-ExplorerFolders).GetEnumerator() | Where-Object { $_.Value -eq $a.folder -and -not $taken.Contains($_.Key) } |
        Select-Object -First 1 -ExpandProperty Key       # Explorer can reopen its folders itself at sign-in
    if (-not $hwnd) {
        $special = $a.folder.StartsWith('::')
        if (-not $special -and -not (Test-Path -LiteralPath $a.folder)) { Write-Log "restore: folder missing: $($a.folder)"; return }
        $getPids = { Get-ExePids $a.exe }
        $known = @([ReopenDesktop.VD]::Windows((& $getPids)) | ForEach-Object Hwnd)
        [void](Start-App $a.exe $(if ($special) { "shell:$($a.folder)" } else { Format-PathArgument $a.folder }))
        $w = Wait-NewWindow $getPids $known
        if (-not $w) { Write-Log "restore: no window appeared for File Explorer $($a.folder)"; return }
        $hwnd = $w.Hwnd
    }
    [void]$taken.Add($hwnd)
    Set-WindowState $hwnd $a.window
    Write-Log "restore: File Explorer $($a.folder) -> desktop $($a.window.desktop + 1)"
}

function Restore-Apps($apps) {
    $script:usedWindows = New-Object 'System.Collections.Generic.HashSet[long]'
    foreach ($a in $apps | Where-Object kind -eq 'explorer') {
        try { Restore-ExplorerWindow $a } catch { Write-Log "restore: File Explorer $($a.folder) failed: $($_.Exception.Message)" }
    }

    # One group is one process that had one or more windows. Place all that are already open before starting
    # anything, so that a window started for one group is never taken for another's.
    $groups = @($apps | Where-Object kind -ne 'explorer' | Group-Object group)
    foreach ($g in $groups) { $g.Group[0].exe = Resolve-Exe $g.Group[0].exe }
    $exes = @($groups | ForEach-Object { $_.Group[0].exe })
    $toStart = foreach ($g in $groups) {
        $a = $g.Group[0]; $saved = @($g.Group | ForEach-Object window)
        try {
            $open = @(Get-OpenWindows $a (Get-ExePids $a.exe))
            # A FAR window in another folder is not the saved one, nor is another document of a program that ran more than once.
            if ($a.kind -eq 'far' -or @($exes -eq $a.exe).Count -gt 1) { $open = @($open | Where-Object Title -eq $a.window.title) }
            $first = $open | Sort-Object { $_.Title -notin $saved.title } | Select-Object -First 1
            if ($first) {
                $open = @($open | Where-Object Pid -eq $first.Pid)
                foreach ($w in $open) { [void]$script:usedWindows.Add($w.Hwnd) }
                $n = Set-MatchingWindows $open $saved
                Write-Log "restore: $($a.name) is already open, placed $n of $($saved.Count) windows"
                continue
            }
        }
        catch { Write-Log "restore: could not place $($a.name): $($_.Exception.Message)"; continue }
        @{ app = $a; saved = $saved; procId = -1; since = $null }
    }

    $waiting = [System.Collections.ArrayList]@()
    foreach ($g in $toStart) {
        $a = $g.app
        try {
            if (-not (Test-Path -LiteralPath $a.exe)) { Write-Log "restore: program missing: $($a.exe)"; continue }
            $arguments = $a.args
            if ($a.kind -eq 'far' -and $a.folder -and (Test-Path -LiteralPath $a.folder)) { $arguments = Format-PathArgument $a.folder }
            $p = Start-App $a.exe $arguments
            if ($p) { $g.procId = $p.Id }
            [void]$waiting.Add($g)
        }
        catch { Write-Log "restore: could not start $($a.name): $($_.Exception.Message)" }
    }

    # Place each one once all its windows are there, or 10 seconds after the first.
    $deadline = (Get-Date).AddSeconds(60)
    while ($waiting.Count -and (Get-Date) -lt $deadline) {
        Start-Sleep 1
        foreach ($g in @($waiting)) {
            $a = $g.app
            try {
                $open = @(Get-OpenWindows $a @($g.procId))
                # The new process may have handed over to another one of the same program.
                if (-not $open -and -not (Get-Process -Id $g.procId -ErrorAction SilentlyContinue)) {
                    $open = @(Get-OpenWindows $a @(Get-ExePids $a.exe | Where-Object { $_ -notin $waiting.procId }))
                }
                if (-not $open) { continue }
                if (-not $g.since) { $g.since = Get-Date; continue }      # let it settle for one round
                if ($open.Count -lt $g.saved.Count -and ((Get-Date) - $g.since).TotalSeconds -lt 10) { continue }
                foreach ($w in $open) { [void]$script:usedWindows.Add($w.Hwnd) }
                $n = Set-MatchingWindows $open $g.saved
                Write-Log "restore: started $($a.name), placed $n of $($g.saved.Count) windows"
            }
            catch { Write-Log "restore: could not place $($a.name): $($_.Exception.Message)" }
            $waiting.Remove($g)
        }
    }
    foreach ($g in $waiting) { Write-Log "restore: no window appeared for $($g.app.name)" }
}

# Windows of these processes that look like the saved one (not a splash screen) and are not placed yet.
function Get-OpenWindows($a, $procIds) {
    [ReopenDesktop.VD]::Windows([int[]]@($procIds)) | Where-Object {
        (Get-ClassStem $_.Class) -eq $a.class -and -not $script:usedWindows.Contains($_.Hwnd) -and [ReopenDesktop.VD]::IsAppWindow($_.Hwnd) }
}

function Invoke-Install {
    Stop-Watcher
    if ($PSScriptRoot -ne $AppDir) {
        New-Item -ItemType Directory -Force $AppDir | Out-Null
        foreach ($f in 'reopen-desktop.ps1', 'VDesk.cs') {
            Copy-Item (Join-Path $PSScriptRoot $f) $AppDir -Force
            Unblock-File (Join-Path $AppDir $f)
        }
    }
    # A downloaded VDesk.cs can be dated before the DLL of an older version, so always compile again.
    try { Remove-Item (Join-Path $Root 'VDesk.dll') } catch { }
    Import-VDesk

    $script = Join-Path $AppDir 'reopen-desktop.ps1'
    $vbs = Join-Path $Root 'run-hidden.vbs'
    @"
' Runs reopen-desktop.ps1 with no console window. Usage: wscript run-hidden.vbs -Save
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""$script"" " & WScript.Arguments(0), 0, False
"@ | Set-Content $vbs -Encoding ascii

    $action  = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$vbs`" -Save"
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                  -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
        -Description 'Snapshots open windows and Claude Code sessions for reopen-desktop.ps1' -Force | Out-Null

    # A task, not a Startup shortcut: Windows 11 starts those last, one app at a time, which can take minutes.
    # Priority 4 is normal; the default for tasks is lower, and restored apps would inherit it.
    $about = 'Restore open windows and Claude Code sessions after a restart'
    try {
        $action   = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$vbs`" -Login"
        $trigger  = New-ScheduledTaskTrigger -AtLogOn -User ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 4
        Register-ScheduledTask -TaskName $LoginTask -Action $action -Trigger $trigger -Settings $settings `
            -Description $about -Force -ErrorAction Stop | Out-Null
        Remove-Item $StartupLnk -ErrorAction SilentlyContinue      # from older versions; both would ask twice
    }
    catch {
        Write-Log "install: no sign-in task, using the Startup folder: $($_.Exception.Message)"
        $sh = New-Object -ComObject WScript.Shell
        $lnk = $sh.CreateShortcut($StartupLnk)
        $lnk.TargetPath = 'wscript.exe'
        $lnk.Arguments = "`"$vbs`" -Login"
        $lnk.Description = $about
        $lnk.Save()
    }
    Start-Process wscript.exe -ArgumentList "`"$vbs`" -Watch"
    Start-Process wscript.exe -ArgumentList "`"$vbs`" -Save"
    Write-Host ''
    Write-Host 'Reopen Desktop is installed. Your open windows are saved every 5 minutes and when Windows restarts or shuts down.'
    Write-Host 'After the next sign-in it asks which ones to bring back.'
    Write-Host "Everything is in $Root; you can delete the downloaded files."
    if (-not [ReopenDesktop.VD]::DesktopsSupported) { Write-Warning $NoDesktops }
}

function Invoke-Uninstall {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $LoginTask -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item $StartupLnk -ErrorAction SilentlyContinue
    Stop-Watcher
    Remove-Item $AppDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "Uninstalled. The snapshots and the log are still in $Root; delete that folder to remove them too."
}

try {
    if ($Install) { Invoke-Install }
    elseif ($Uninstall) { Invoke-Uninstall }
    elseif ($Save) { Invoke-Save }
    elseif ($Restore) { Invoke-Restore }
    elseif ($Watch) { Start-Watcher }
    elseif ($Login) {
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', "`"$PSCommandPath`"", '-Restore'
        Start-Watcher
    }
    else { Get-Help $PSCommandPath -Detailed }
}
catch { Write-Log "error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"; throw }
