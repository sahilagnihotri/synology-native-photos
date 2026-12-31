<#
Builds the installer: app (Release), signatures, setup program.
Output: build/windows/MySynologyPhotos-Setup-<version>.exe
Usage: scripts/windows/installer.ps1 [-SkipAppBuild]
Needs Inno Setup 6 and installs it with winget when it is missing.
#>
param([switch]$SkipAppBuild)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"

function Find-InnoSetup {
    "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe", "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe" |
        Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not (Find-InnoSetup)) {
    Write-Step 'Installing Inno Setup 6'
    Invoke-Native winget install --id JRSoftware.InnoSetup --exact --scope user --silent --accept-package-agreements --accept-source-agreements
}
$iscc = Find-InnoSetup
if (-not $iscc) { throw 'Inno Setup 6 is not installed.' }

if (-not $SkipAppBuild) { & "$PSScriptRoot\build-app.ps1" -Configuration Release }
$app = Join-Path $BuildDir 'app'
Write-Step 'Signing the app'
# Files that Microsoft and others signed keep that signature. The rest gets ours,
# because Windows Smart App Control wants every file signed.
$own = @(Get-ChildItem $app -Recurse -File | Where-Object { $_.Extension -in '.exe', '.dll' -and
    ($_.Name -match '^(MySynologyPhotos|photoscore)' -or (Get-AuthenticodeSignature $_.FullName).Status -eq 'NotSigned') } | ForEach-Object FullName)
& "$PSScriptRoot\sign.ps1" @own

$version = (Get-Item "$app\MySynologyPhotos.exe").VersionInfo.FileVersion
$version = ([version]$version).ToString(3)
Write-Step "Building the installer $version"
# Inno Setup signs the setup program and the uninstaller through sign.ps1 too. $q is a quote, $f the file.
# The PowerShell that runs this script, because Windows PowerShell started below PowerShell 7
# gets the module path of 7 and then has no certificate commands.
$shell = (Get-Process -Id $PID).Path
$sign = "`$q$shell`$q -NoProfile -ExecutionPolicy Bypass -File `$q$PSScriptRoot\sign.ps1`$q `$f"
Invoke-Native $iscc /Q "/DAppVersion=$version" "/DAppFolder=$app" "/O$BuildDir" "/Ssign=$sign" (Join-Path $WindowsDir 'installer\setup.iss')
$setup = Join-Path $BuildDir "MySynologyPhotos-Setup-$version.exe"
if (-not (Test-Path $setup)) { throw 'Inno Setup made no installer.' }
Write-Step ("Installer: {0} ({1:0} MB)" -f $setup, ((Get-Item $setup).Length / 1MB))
Write-Host "SHA-256: $((Get-FileHash $setup -Algorithm SHA256).Hash)"
