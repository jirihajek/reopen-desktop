<#
.SYNOPSIS
  Saves and restores Chrome windows and Claude Code sessions (in Windows Terminal) across a Windows restart,
  including which virtual desktop each window was on and its position.

.EXAMPLE
  desktop-restore.ps1 -Save                 # take a snapshot now (a scheduled task does this every 5 minutes)
  desktop-restore.ps1 -Restore              # ask, then restore the newest snapshot from before this sign-in
  desktop-restore.ps1 -Restore -Latest      # the same with the newest snapshot, even one taken after sign-in
  desktop-restore.ps1 -Restore -Yes         # restore without asking
  desktop-restore.ps1 -Restore -WhatIf      # list what would be restored
  desktop-restore.ps1 -Watch                # stay running and save when Windows restarts, shuts down or signs out
  desktop-restore.ps1 -Login                # what runs at sign-in: -Restore in the background, then -Watch
  desktop-restore.ps1 -Install / -Uninstall # set up / remove all of the above
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Save, [switch]$Restore, [switch]$Latest, [string]$Snapshot, [switch]$Yes, [string]$Reason = 'scheduled',
    [switch]$Watch, [switch]$Login, [switch]$Install, [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'

$Root      = Join-Path $env:LOCALAPPDATA 'DesktopRestore'
$SnapDir   = Join-Path $Root 'snapshots'
$LogFile   = Join-Path $Root 'desktop-restore.log'
$KeepSnaps = 300                       # about a day of 5-minute snapshots
$Chrome    = "${env:ProgramFiles}\Google\Chrome\Application\chrome.exe"
$TaskName  = 'DesktopRestore-Save'
$Marker    = Join-Path $Root 'last-restored.txt'   # name of the last snapshot restored or declined
$RestoringName = 'Local\DesktopRestoreRestoring'  # this mutex exists while a restore is asking or running
$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'DesktopRestore.lnk'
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
    if ('DesktopRestore.VD' -as [type]) { return }
    # Leftovers from recompiles while a running watcher held VDesk.dll; locked ones stay until it exits.
    Get-ChildItem $Root -Filter 'VDesk-*.dll' | Remove-Item -ErrorAction SilentlyContinue
    $src = Join-Path $PSScriptRoot 'VDesk.cs'
    $dll = Join-Path $Root 'VDesk.dll'
    if (-not (Test-Path $dll) -or (Get-Item $dll).LastWriteTime -lt (Get-Item $src).LastWriteTime) {
        # Compile to a new name: a loaded DLL can be locked by a running save.
        $dll = Join-Path $Root ("VDesk-{0:yyyyMMddHHmmss}.dll" -f (Get-Date))
        Add-Type -Path $src -OutputAssembly $dll -OutputType Library -ReferencedAssemblies System.Windows.Forms
        Copy-Item $dll (Join-Path $Root 'VDesk.dll') -Force -ErrorAction SilentlyContinue
    }
    Add-Type -Path $dll
}

# Main Chrome browser processes, leaving out Playwright/automation instances with their own profile dir.
function Get-ChromeBrowserPids {
    @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine -notmatch '--type=|--user-data-dir|--remote-debugging' } |
        ForEach-Object { [int]$_.ProcessId })
}

function Get-WtPids { @(Get-Process WindowsTerminal -ErrorAction SilentlyContinue | ForEach-Object Id) }

function Get-WindowState($w) {
    [ordered]@{ title = $w.Title; desktop = $w.Desktop; showCmd = $w.ShowCmd; restoreMax = $w.RestoreMax
                rect = @($w.Left, $w.Top, $w.Right, $w.Bottom) }
}

function Get-LiveClaudeSessions {
    $claudePids = @(Get-Process claude -ErrorAction SilentlyContinue | ForEach-Object Id)
    foreach ($f in Get-ChildItem (Join-Path $env:USERPROFILE '.claude\sessions\*.json') -ErrorAction SilentlyContinue) {
        try { $s = Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
        if ($s.kind -eq 'interactive' -and $claudePids -contains $s.pid) { $s }
    }
}

# True until the restore offered at sign-in is answered and done. Saving before that would make a nearly
# empty snapshot the newest one, and the next sign-in would offer that instead.
function Test-RestorePending {
    $m = $null
    if ([System.Threading.Mutex]::TryOpenExisting($RestoringName, [ref]$m)) { $m.Dispose(); return $true }
    # Right after sign-in the restore may not have started yet.
    if (((Get-Date) - [DesktopRestore.VD]::SignInTime()).TotalMinutes -ge 3) { return $false }
    $file = Select-Snapshot
    [bool]$file -and -not (Test-Answered $file)
}

function Test-Answered($file) { (Test-Path $Marker) -and (Get-Content $Marker) -eq $file.Name }

function Invoke-Save {
    Import-VDesk
    if (Test-RestorePending) { Write-Log "save ($Reason): skipped, a restore is waiting or running"; return }
    [DesktopRestore.VD]::Reset()
    $wtWindows = @{}
    foreach ($w in [DesktopRestore.VD]::Windows((Get-WtPids))) { $wtWindows[$w.Hwnd] = $w }

    $sessions = foreach ($s in Get-LiveClaudeSessions) {
        $hwnd = [DesktopRestore.VD]::TerminalWindowOf($s.pid)
        $entry = [ordered]@{ sessionId = $s.sessionId; cwd = $s.cwd; name = $s.name }
        if ($wtWindows.ContainsKey($hwnd)) { $entry.window = Get-WindowState $wtWindows[$hwnd] }
        $entry
    }
    $chrome = foreach ($w in [DesktopRestore.VD]::Windows((Get-ChromeBrowserPids))) {
        if ($w.Class -eq 'Chrome_WidgetWin_1') { Get-WindowState $w }
    }
    $sessions = @($sessions); $chrome = @($chrome)
    if ($sessions.Count -eq 0 -and $chrome.Count -eq 0) {
        Write-Log 'save: nothing to save, keeping previous snapshots'
        return
    }
    $snap = [ordered]@{
        time = (Get-Date).ToString('o'); desktops = [DesktopRestore.VD]::DesktopCount()
        claude = $sessions; chrome = $chrome
    }
    $file = Join-Path $SnapDir ("snap-{0:yyyyMMdd-HHmmss}.json" -f (Get-Date))
    $snap | ConvertTo-Json -Depth 6 | Set-Content $file -Encoding utf8
    Get-ChildItem $SnapDir -Filter 'snap-*.json' | Sort-Object Name -Descending |
        Select-Object -Skip $KeepSnaps | Remove-Item -Force
    Write-Log "save ($Reason): $($sessions.Count) Claude sessions, $($chrome.Count) Chrome windows -> $(Split-Path $file -Leaf)"
}

# Waits until a new window appears for the given processes; returns it or $null.
function Wait-NewWindow([scriptblock]$getPids, [long[]]$known, [int]$timeoutSec = 20) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $new = [DesktopRestore.VD]::Windows((& $getPids)) | Where-Object { $known -notcontains $_.Hwnd } | Select-Object -First 1
        if ($new) { return $new }
    }
    $null
}

function Set-WindowState([long]$hwnd, $state) {
    if ($null -eq $state) { return }
    $h = [IntPtr]$hwnd
    $r = $state.rect
    [DesktopRestore.VD]::Place($h, $r[0], $r[1], $r[2], $r[3], $state.showCmd, [bool]$state.restoreMax)
    if ($state.desktop -ge 0) { [void][DesktopRestore.VD]::MoveToDesktop($h, $state.desktop) }
}

function Select-Snapshot {
    if ($Snapshot) { return Get-Item $Snapshot }
    $snaps = Get-ChildItem $SnapDir -Filter 'snap-*.json' | Sort-Object Name -Descending
    if ($Latest) { return $snaps | Select-Object -First 1 }
    Import-VDesk
    $signIn = [DesktopRestore.VD]::SignInTime()
    $snaps | Where-Object { $_.LastWriteTime -lt $signIn } | Select-Object -First 1
}

# Right after sign-in, give Explorer and the virtual-desktop service time to start.
function Wait-ShellReady {
    $signIn = [DesktopRestore.VD]::SignInTime()
    $deadline = (Get-Date).AddMinutes(2)
    while ((Get-Date) -lt $deadline -and
           (-not (Get-Process explorer -ErrorAction SilentlyContinue) -or ((Get-Date) - $signIn).TotalSeconds -lt 30)) {
        Start-Sleep 2
    }
}

# Lists what the snapshot holds; returns @{ claude = <chosen sessions>; chrome = <bool> }, or $null for "Not now".
function Show-RestoreDialog($snap, $file) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $claude = @($snap.claude); $chrome = @($snap.chrome)
    $live = @(Get-LiveClaudeSessions | ForEach-Object sessionId)

    $form = New-Object System.Windows.Forms.Form -Property @{
        Text = 'Restore desktop'; StartPosition = 'CenterScreen'; Size = New-Object System.Drawing.Size(820, 560)
        TopMost = $true; Font = New-Object System.Drawing.Font('Segoe UI', 9.5); MinimizeBox = $false }

    $list = New-Object System.Windows.Forms.ListView -Property @{
        View = 'Details'; CheckBoxes = $true; FullRowSelect = $true; Dock = 'Fill'; HeaderStyle = 'Nonclickable' }
    [void]$list.Columns.Add('Window', 470); [void]$list.Columns.Add('Desktop', 70); [void]$list.Columns.Add('Folder', 240)
    $gClaude = New-Object System.Windows.Forms.ListViewGroup("Claude Code: $($claude.Count) sessions, each in its own terminal window")
    $gChrome = New-Object System.Windows.Forms.ListViewGroup("Chrome: $($chrome.Count) windows (they come back together)")
    $list.Groups.AddRange(@($gClaude, $gChrome))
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
        $item.Tag = 'chrome'; $item.Checked = $true
        [void]$list.Items.Add($item)
    }
    # Chrome restores all its windows at once, so its rows are ticked and unticked together.
    $script:syncing = $false
    $list.add_ItemChecked({ param($sender, $e)
        if ($script:syncing -or $e.Item.Tag -ne 'chrome') { return }
        $script:syncing = $true
        foreach ($i in $sender.Items) { if ($i.Tag -eq 'chrome') { $i.Checked = $e.Item.Checked } }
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
    $form.add_Shown({ [DesktopRestore.VD]::ForceShow($form.Handle); $form.Activate(); $ok.Focus() })

    Import-VDesk
    if ($form.ShowDialog() -ne 'OK') { return $null }
    $checked = @($list.Items | Where-Object Checked)
    @{ claude = @($checked | Where-Object { $_.Tag -ne 'chrome' } | ForEach-Object Tag)
       chrome = [bool]($checked | Where-Object { $_.Tag -eq 'chrome' }) }
}

# Stays running with a hidden window; saves when Windows asks to end the session.
function Start-Watcher {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\DesktopRestoreWatcher')
    if (-not $mutex.WaitOne(0)) { Write-Log 'watch: already running'; return }
    Add-Type -AssemblyName System.Windows.Forms
    Import-VDesk
    # The save runs in this process, in a second runspace with its own thread (see ShutdownWatcher).
    $script:saveRunspace = [runspacefactory]::CreateRunspace()
    $script:saveRunspace.ApartmentState = 'MTA'
    $script:saveRunspace.Open()
    $script:watcher = New-Object DesktopRestore.ShutdownWatcher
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
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'desktop-restore\.ps1.*-(Watch|Login)' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host "Stopped the running watcher (pid $($_.ProcessId))." }
}

function Invoke-Restore {
    $file = Select-Snapshot
    if (-not $file) { Write-Log 'restore: no snapshot from before this sign-in'; Write-Warning 'No snapshot to restore.'; return }
    $snap = Get-Content $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $Snapshot -and -not $Latest -and (Test-Answered $file)) {
        Write-Log "restore: $($file.Name) was already restored"; return
    }
    Write-Log "restore: from $($file.Name) ($(@($snap.claude).Count) Claude sessions, $(@($snap.chrome).Count) Chrome windows)"

    if ($WhatIfPreference) {
        foreach ($s in $snap.claude) { "Claude  desktop $($s.window.desktop + 1)  $($s.name)  [$($s.cwd)]  --resume $($s.sessionId)" }
        foreach ($c in $snap.chrome) { "Chrome  desktop $($c.desktop + 1)  $($c.title)" }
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
        Write-Log "restore: user chose $($snap.claude.Count) Claude sessions, Chrome: $($choice.chrome)"
    }
    Import-VDesk
    Wait-ShellReady
    [DesktopRestore.VD]::EnsureDesktops([int]$snap.desktops)

    # Chrome first: it takes the longest to bring its windows back.
    $chromeWanted = @($snap.chrome).Count -gt 0
    if ($chromeWanted -and (Get-ChromeBrowserPids).Count -eq 0) {
        Start-Process $Chrome -ArgumentList '--restore-last-session'
        Write-Log 'restore: started Chrome with --restore-last-session'
    }

    # Claude Code sessions, one Windows Terminal window each.
    $live = @(Get-LiveClaudeSessions | ForEach-Object sessionId)
    foreach ($s in $snap.claude) {
        if ($live -contains $s.sessionId) { Write-Log "restore: $($s.name) is already running"; continue }
        if (-not (Test-Path $s.cwd)) { Write-Log "restore: folder missing for $($s.name): $($s.cwd)"; continue }
        $known = @([DesktopRestore.VD]::Windows((Get-WtPids)) | ForEach-Object Hwnd)
        Start-Process wt.exe -ArgumentList "-w new -d `"$($s.cwd)`" cmd /k claude --resume $($s.sessionId)"
        $w = Wait-NewWindow { Get-WtPids } $known
        if ($w) { Set-WindowState $w.Hwnd $s.window; Write-Log "restore: Claude $($s.name) -> desktop $($s.window.desktop + 1)" }
        else { Write-Log "restore: no window appeared for Claude $($s.name)" }
    }

    if ($chromeWanted) { Restore-ChromeWindows @($snap.chrome) }
    Set-Content $Marker $file.Name
    Write-Log 'restore: done'
}

function Restore-ChromeWindows($saved) {
    # Wait until Chrome's window count stops changing (or it has them all).
    $deadline = (Get-Date).AddSeconds(90); $last = -1; $stableSince = Get-Date
    while ((Get-Date) -lt $deadline) {
        $cur = @([DesktopRestore.VD]::Windows((Get-ChromeBrowserPids)) | Where-Object Class -eq 'Chrome_WidgetWin_1')
        if ($cur.Count -ne $last) { $last = $cur.Count; $stableSince = Get-Date }
        if ($cur.Count -ge $saved.Count -or ($cur.Count -gt 0 -and ((Get-Date) - $stableSince).TotalSeconds -ge 10)) { break }
        Start-Sleep 1
    }
    Start-Sleep 3   # let titles settle as tabs load
    $cur = [System.Collections.ArrayList]@([DesktopRestore.VD]::Windows((Get-ChromeBrowserPids)) | Where-Object Class -eq 'Chrome_WidgetWin_1')
    $todo = [System.Collections.ArrayList]@($saved)

    # 1) Same title (the active tab is restored, so its title usually matches).
    foreach ($s in @($todo)) {
        $m = $cur | Where-Object { $_.Title -eq $s.title } | Select-Object -First 1
        if ($m) { Set-WindowState $m.Hwnd $s; $cur.Remove($m); $todo.Remove($s) }
    }
    # 2) The rest by nearest saved position. Chrome restores window bounds, so this is usually exact.
    foreach ($s in @($todo)) {
        if ($cur.Count -eq 0) { break }
        $m = $cur | Sort-Object { [math]::Abs($_.Left - $s.rect[0]) + [math]::Abs($_.Top - $s.rect[1]) +
                                  [math]::Abs($_.Right - $s.rect[2]) + [math]::Abs($_.Bottom - $s.rect[3]) } | Select-Object -First 1
        Set-WindowState $m.Hwnd $s; $cur.Remove($m); $todo.Remove($s)
    }
    Write-Log "restore: placed $($saved.Count - $todo.Count) of $($saved.Count) Chrome windows"
}

function Invoke-Install {
    $vbs = Join-Path $Root 'run-hidden.vbs'
    @"
' Runs desktop-restore.ps1 with no console window. Usage: wscript run-hidden.vbs -Save
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""$PSCommandPath"" " & WScript.Arguments(0), 0, False
"@ | Set-Content $vbs -Encoding ascii

    $action  = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$vbs`" -Save"
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                  -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
        -Description 'Snapshots Chrome windows and Claude Code sessions for desktop-restore.ps1' -Force | Out-Null

    $sh = New-Object -ComObject WScript.Shell
    $lnk = $sh.CreateShortcut($StartupLnk)
    $lnk.TargetPath = 'wscript.exe'
    $lnk.Arguments = "`"$vbs`" -Login"
    $lnk.Description = 'Restore Chrome windows and Claude Code sessions after a restart'
    $lnk.Save()
    Stop-Watcher
    Start-Process wscript.exe -ArgumentList "`"$vbs`" -Watch"
    Write-Host "Installed: task '$TaskName' saves every 5 minutes; a watcher (started now and at every sign-in)"
    Write-Host "saves when Windows restarts or shuts down; '$StartupLnk' offers the restore at sign-in."
    Write-Host "Snapshots and log: $Root"
}

function Invoke-Uninstall {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item $StartupLnk -ErrorAction SilentlyContinue
    Stop-Watcher
    Write-Host "Removed the scheduled task and the startup shortcut. Snapshots are kept in $Root."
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
