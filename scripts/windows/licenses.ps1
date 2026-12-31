<#
Collects the license texts of everything the Windows app is delivered with.
Output: <app folder>/licenses with ThirdPartyNotices.txt (libraries of the core
DLL, NuGet packages, .NET) and RustStandardLibrary.html.
build-app.ps1 runs it for a Release build. It stops when a library has no text,
so a new dependency cannot get into the installer without one.
Usage: scripts/windows/licenses.ps1 [-AppFolder build/windows/app]
#>
param([string]$AppFolder)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
Initialize-Cargo
if (-not $AppFolder) { $AppFolder = Join-Path $BuildDir 'app' }
$texts = [ordered]@{} # license text -> names of the libraries that come with it

function Add-Text([string]$Name, [string[]]$Files) {
    foreach ($file in $Files) {
        $text = [IO.File]::ReadAllText($file).Replace("`r`n", "`n").Trim()
        if (-not $texts.Contains($text)) { $texts[$text] = [Collections.Generic.List[string]]::new() }
        if (-not $texts[$text].Contains($Name)) { $texts[$text].Add($Name) }
    }
}
function Find-Text([string]$Folder) {
    @(Get-ChildItem $Folder -File | Where-Object Name -match '^(licen[sc]e|copying|unlicense|notice|third-?party-?notices)' | Sort-Object Name | ForEach-Object FullName)
}

Push-Location $RepoRoot
try { $tree = Invoke-Native cargo tree --locked -p photoscore -e normal --target $RustTarget --prefix none -f '{p}|{l}|{r}' } finally { Pop-Location }
$registry = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE '.cargo' }
$crates = @($tree | Where-Object { $_ -match '^\S+ v' -and $_ -notmatch '\([A-Za-z]:\\' } | ForEach-Object { $_ -replace ' \(\*\)', '' -replace ' \(proc-macro\)', '' } | Sort-Object -Unique)
foreach ($crate in $crates) {
    $title, $license, $source = $crate -split '\|'
    $name, $version = $title -split ' v'
    $folder = @(Get-ChildItem "$registry\registry\src\*\$name-$version" -Directory | Select-Object -First 1)
    if (-not $folder) { throw "The source of $title is not in the cargo registry." }
    $files = Find-Text $folder.FullName
    # These come without a file: the license named in their Cargo.toml applies.
    if (-not $files -and $license -eq 'MPL-2.0') { $files = "$PSScriptRoot\licenses\MPL-2.0.txt" }
    if (-not $files -and $license -match 'Apache-2.0') { $files = Join-Path (Invoke-Native rustc --print sysroot) 'share\doc\rust\licenses\Apache-2.0.txt' }
    if (-not $files) { throw "$title ($license) has no license text." }
    Add-Text "$name $version ($license), $source" $files
}

$assets = Get-Content (Join-Path $BuildDir 'dotnet\obj\MySynologyPhotos.App\project.assets.json') -Raw | ConvertFrom-Json
$deps = Get-Content (Join-Path $AppFolder 'MySynologyPhotos.deps.json') -Raw | ConvertFrom-Json
$packages = @($assets.libraries.PSObject.Properties | Where-Object { $_.Value.type -eq 'package' } | ForEach-Object Name) +
    @($deps.libraries.PSObject.Properties.Name | Where-Object { $_ -like 'runtimepack.*' } | ForEach-Object { $_ -replace '^runtimepack\.', '' })
$packages = @($packages | Where-Object { $_ -notmatch 'BuildTools' } | Sort-Object -Unique) # tools of the build, not delivered
foreach ($package in $packages) {
    $folder = Join-Path @($assets.packageFolders.PSObject.Properties.Name)[0] $package.ToLowerInvariant()
    $files = Find-Text $folder
    if (-not $files -and $package -like 'Microsoft.Graphics.Win2D/*') { $files = "$PSScriptRoot\licenses\Win2D.txt" }
    if (-not $files -and $package -like 'Microsoft.Windows.SDK.NET.Ref/*') { $files = "$PSScriptRoot\licenses\WindowsSdk.txt" }
    if (-not $files) { throw "$package has no license text." }
    Add-Text ($package -replace '/', ' ') $files
}

$out = Join-Path $AppFolder 'licenses'
[void](New-Item $out -ItemType Directory -Force)
Copy-Item (Join-Path (Invoke-Native rustc --print sysroot) 'share\doc\rust\COPYRIGHT-library.html') "$out\RustStandardLibrary.html"
Copy-Item (Join-Path $RepoRoot 'LICENSE') "$out\MySynologyPhotos.txt"
$line = '=' * 78
$body = foreach ($text in $texts.Keys) { "$line`n$($texts[$text] -join "`n")`n$line`n`n$text`n" }
$head = "MySynology Photos for Windows. Author: Sahil Agnihotri.`nCopyright (c) 2026 Sahil Agnihotri. Its own license (MIT) is in MySynologyPhotos.txt.`n`nIt contains the libraries below. Each block names the`nlibraries and then their license. The source of a library is at the address`nbehind its name. The Rust standard library is in RustStandardLibrary.html.`nThe map comes from Natural Earth and SQLite from sqlite.org; both are in the`npublic domain.`n"
[IO.File]::WriteAllText("$out\ThirdPartyNotices.txt", (("$head`n" + ($body -join "`n")) -replace "`n", "`r`n"))
Write-Step "License texts: $($crates.Count) crates, $($packages.Count) packages, $($texts.Count) different texts"
