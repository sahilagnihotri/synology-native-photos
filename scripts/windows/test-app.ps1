<#
Runs the Windows app tests in Debug and in Release. Both matter: the tests call
photoscore.dll, and mistakes across a language boundary often show in only one.
Builds the core DLL first, so a fresh clone needs no other step.

Usage: scripts/windows/test-app.ps1 [-Configuration Debug|Release|Both]
#>
param([ValidateSet('Debug', 'Release', 'Both')][string]$Configuration = 'Both')

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
$project = Join-Path $WindowsDir 'tests\MySynologyPhotos.Tests'
$configurations = if ($Configuration -eq 'Both') { 'Debug', 'Release' } else { $Configuration }

foreach ($c in $configurations) {
    & "$PSScriptRoot\build-core.ps1" -Configuration $c.ToLower()
    Write-Step "Building the tests ($c)"
    Invoke-Native dotnet build $project -c $c -v quiet -nologo
}
foreach ($c in $configurations) {
    Write-Step "Tests ($c)"
    Invoke-Native (Join-Path $BuildDir "dotnet\bin\MySynologyPhotos.Tests\$($c.ToLower())\MySynologyPhotos.Tests.exe")
}
