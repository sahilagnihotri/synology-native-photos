<#
Installs the app for the current user, starts it, installs over the running app,
cleans up its data and uninstalls it. It stops before it changes anything when
the app or its data is already on this PC, so it cannot remove a real sign in.
Usage: scripts/windows/test-installer.ps1 [<setup.exe>]
#>
param([string]$Setup)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
if (-not $Setup) { $Setup = Get-ChildItem "$BuildDir\MySynologyPhotos-Setup-*.exe" | Sort-Object LastWriteTime | Select-Object -Last 1 -ExpandProperty FullName }
if (-not $Setup) { throw 'No installer. Run scripts/windows/installer.ps1 first.' }
$folder = Join-Path $env:LOCALAPPDATA 'Programs\MySynologyPhotos'
$data = Join-Path $env:LOCALAPPDATA 'MySynologyPhotos'
$link = Join-Path ([Environment]::GetFolderPath('Programs')) 'MySynology Photos.lnk'
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{6B0E2C57-3C0B-4B7E-9C58-7D1B7C6A9F21}_is1'
$exe = Join-Path $folder 'MySynologyPhotos.exe'
if ((cmdkey /list | Out-String) -match 'MySynologyPhotos/') { throw 'A sign in of the app is saved on this PC. Not testing here.' }
foreach ($path in $folder, $data, $key) { if (Test-Path $path) { throw "$path exists. The app is in use on this PC. Not testing here." } }

function Invoke-Setup([string]$File, [string[]]$Arguments) {
    $p = Start-Process $File -ArgumentList $Arguments -PassThru -Wait
    if ($p.ExitCode -ne 0) { throw "$(Split-Path $File -Leaf) failed with code $($p.ExitCode)" }
}
function Assert([string]$What, [bool]$Good) { if (-not $Good) { throw "Failed: $What" }; Write-Host "  ok  $What" }
function Start-App {
    $p = Start-Process $exe -PassThru
    for ($i = 0; $i -lt 80; $i++) { Start-Sleep -Milliseconds 250; $p.Refresh(); if ($p.HasExited -or $p.MainWindowHandle -ne 0) { break } }
    Assert 'the installed app opens its window' (-not $p.HasExited -and $p.MainWindowTitle -eq 'MySynology Photos')
    $p
}
$silent = '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'
$app = $null
try {
    Write-Step 'Install'
    Invoke-Setup $Setup $silent
    Assert 'the app is there' (Test-Path $exe)
    Assert 'the license texts are there' ((Get-Item "$folder\licenses\ThirdPartyNotices.txt").Length -gt 100KB)
    Assert 'the Start menu has it' (Test-Path $link)
    Assert 'Windows lists it under installed apps' ((Get-ItemProperty $key).DisplayName -like 'MySynology Photos*')
    Assert 'Windows shows the author' ((Get-ItemProperty $key).Publisher -eq 'Sahil Agnihotri' -and (Get-Item $exe).VersionInfo.LegalCopyright -like '*Sahil Agnihotri')
    Assert 'the app and the uninstaller are signed' (-not (Get-ChildItem $folder -Filter *.exe | Get-AuthenticodeSignature | Where-Object { $_.Status -in 'NotSigned', 'HashMismatch' }))
    $app = Start-App
    Assert 'it made its data folder' (Test-Path "$data\db")
    Assert 'it logged no error' (-not (Test-Path "$data\last-error.txt"))

    Write-Step 'Update while the app runs'
    Invoke-Setup $Setup $silent
    Assert 'the old app was closed' $app.WaitForExit(5000)
    Assert 'the data is still there' (Test-Path "$data\db")
    $app = Start-App

    Write-Step 'Uninstall while the app runs'
    $p = Start-Process "$folder\unins000.exe" -ArgumentList $silent -PassThru -Wait
    Assert 'it refuses and leaves everything' ($p.ExitCode -ne 0 -and (Test-Path $exe) -and -not $app.HasExited)
    $p = Start-Process $exe -ArgumentList 'forget' -PassThru -Wait
    Assert 'the cleanup refuses too' ($p.ExitCode -eq 1 -and (Test-Path "$data\db"))
    Stop-Process -Id $app.Id; $app.WaitForExit()

    Write-Step 'Clean up and uninstall'
    $p = Start-Process $exe -ArgumentList 'forget' -PassThru -Wait
    Assert 'the cleanup reports success' ($p.ExitCode -eq 0)
    Assert 'the data folder is gone' (-not (Test-Path $data))
}
finally {
    if ($app -and -not $app.HasExited) { Stop-Process -Id $app.Id }
    if (Test-Path "$folder\unins000.exe") { Invoke-Setup "$folder\unins000.exe" $silent }
}
for ($i = 0; $i -lt 40 -and (Test-Path $folder); $i++) { Start-Sleep -Milliseconds 250 } # the uninstaller removes itself last
foreach ($path in $folder, $link, $key) { Assert "removed: $path" (-not (Test-Path $path)) }
Write-Step 'Installer test passed'
