# Downloads Reopen Desktop and installs it for the current user. The README shows how to run this from the web.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $dir = Join-Path ([IO.Path]::GetTempPath()) "reopen-desktop-$([guid]::NewGuid())"
    New-Item -ItemType Directory $dir | Out-Null
    try {
        foreach ($f in 'reopen-desktop.ps1', 'VDesk.cs') {
            Invoke-WebRequest "https://raw.githubusercontent.com/jirihajek/reopen-desktop/HEAD/$f" -OutFile (Join-Path $dir $f) -UseBasicParsing
        }
        powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'reopen-desktop.ps1') -Install
    }
    finally { Remove-Item $dir -Recurse -Force }
}
