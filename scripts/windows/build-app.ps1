<#
Builds the Windows app with its core DLL.
  Debug    build/windows/dotnet/bin/MySynologyPhotos.App/debug_win-x64
  Release  build/windows/app, complete with .NET and the Windows App SDK
Usage: scripts/windows/build-app.ps1 [-Configuration Debug|Release]
#>
param([ValidateSet('Debug', 'Release')][string]$Configuration = 'Release')
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
$project = Join-Path $WindowsDir 'src\MySynologyPhotos.App'

& "$PSScriptRoot\build-core.ps1" -Configuration $Configuration.ToLower()
Write-Step "Building the app ($Configuration)"
if ($Configuration -eq 'Debug') { Invoke-Native dotnet build $project -c Debug -v quiet -nologo; return }
# An empty folder first, so no file of an older version ends up in the installer.
$out = Join-Path $BuildDir 'app'
if (Test-Path $out) { Remove-Item $out -Recurse -Force }
Invoke-Native dotnet publish $project -c Release -o $out -v quiet -nologo -p:PublishReadyToRun=true
if (-not (Test-Path "$out\MySynologyPhotos.exe")) { throw 'The build made no MySynologyPhotos.exe.' }
if (-not (Test-Path "$out\photoscore.dll")) { throw 'photoscore.dll is missing from the app.' }
Write-Step "App in $out"
