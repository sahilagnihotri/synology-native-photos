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
Invoke-Native dotnet publish $project -c Release -o $out -v quiet -nologo '-p:PublishReadyToRun=true' '-p:DebugType=none'
if (-not (Test-Path "$out\MySynologyPhotos.exe")) { throw 'The build made no MySynologyPhotos.exe.' }
if (-not (Test-Path "$out\photoscore.dll")) { throw 'photoscore.dll is missing from the app.' }
& "$PSScriptRoot\licenses.ps1" -AppFolder $out
# The installer may be shared, so it must not tell who built it.
foreach ($file in Get-ChildItem $out -Recurse -File -Include 'MySynologyPhotos*', 'photoscore*') {
    $text = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($file.FullName))
    foreach ($form in "\Users\$env:USERNAME", ("\Users\$env:USERNAME" -replace '(.)', "`$1`0")) {
        if ($text.IndexOf($form, [StringComparison]::OrdinalIgnoreCase) -ge 0) { throw "$($file.Name) contains the path of your user folder." }
    }
}
Write-Step "App in $out"
