<#
Builds the shared Rust core as photoscore.dll for the Windows app and
regenerates the C# bindings from it.

  powershell -File scripts/windows/build-core.ps1                 # release
  powershell -File scripts/windows/build-core.ps1 -Configuration debug
  powershell -File scripts/windows/build-core.ps1 -CheckBindings  # fail if the tracked bindings are stale

Output: build/windows/core/<configuration>/photoscore.dll (gitignored) and
platforms/windows/src/MySynologyPhotos.Interop/Generated/*.cs (tracked, like the Mac's Swift).

Self healing: runs setup.ps1 when cargo is missing, and builds the pinned
uniffi-bindgen-cs into build/windows/tools when it is not there.
Works in Windows PowerShell 5.1 and PowerShell 7.
#>
param(
    [ValidateSet('release', 'debug')] [string]$Configuration = 'release',
    [switch]$CheckBindings
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"

# The part after the plus is the UniFFI version it speaks. It must match the
# uniffi version in Cargo.lock (0.29.x), so bump the two together.
$BindgenTag = 'v0.10.0+v0.29.4'
$BindgenCommit = 'e4f18be96ca812571fd85fc39555646158b06b9c' # of that tag: a tag can be moved

Initialize-Cargo
$tools = Join-Path $BuildDir 'tools'
$bindgen = Join-Path $tools 'bin\uniffi-bindgen-cs.exe'
$stamp = Join-Path $tools 'bindgen.tag'
$have = if (Test-Path $stamp) { (Get-Content $stamp -Raw).Trim() } else { '' }
if (-not (Test-Path $bindgen) -or $have -ne $BindgenTag) {
    Write-Step "Building uniffi-bindgen-cs $BindgenTag (first run only)"
    Invoke-Native cargo install uniffi-bindgen-cs --git https://github.com/NordSecurity/uniffi-bindgen-cs --rev $BindgenCommit --locked --force --root $tools
    Set-Content -Path $stamp -Value $BindgenTag -Encoding ascii
}

# Static CRT: the installed app then needs no Visual C++ redistributable. A
# target dir of its own keeps these flags from invalidating the test build.
Write-Step "Building photoscore.dll ($Configuration)"
$targetDir = Join-Path $BuildDir 'cargo'
$cargoArgs = @('build', '--locked', '-p', 'photoscore', '--lib', '--target', $RustTarget, '--target-dir', $targetDir)
if ($Configuration -eq 'release') { $cargoArgs += '--release' }
# Error messages carry source paths, and those contain the Windows user name.
$cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE '.cargo' }
$rustupHome = if ($env:RUSTUP_HOME) { $env:RUSTUP_HOME } else { Join-Path $env:USERPROFILE '.rustup' }
$flags = '-C', 'target-feature=+crt-static', "--remap-path-prefix=$RepoRoot=src", "--remap-path-prefix=$cargoHome=cargo", "--remap-path-prefix=$rustupHome=rustup"
$oldFlags = $env:CARGO_ENCODED_RUSTFLAGS
$env:CARGO_ENCODED_RUSTFLAGS = $flags -join [char]0x1f # unlike RUSTFLAGS this allows blanks in a path
try { Push-Location $RepoRoot; Invoke-Native cargo @cargoArgs } finally { Pop-Location; $env:CARGO_ENCODED_RUSTFLAGS = $oldFlags }

$built = Join-Path $targetDir "$RustTarget\$Configuration\photoscore.dll"
$outDir = Join-Path $BuildDir "core\$Configuration"
New-Item -ItemType Directory -Force $outDir | Out-Null
Copy-Item $built $outDir -Force

Write-Step 'Generating C# bindings'
$tracked = Join-Path $WindowsDir 'src\MySynologyPhotos.Interop\Generated'
$fresh = Join-Path $BuildDir 'bindings'
New-Item -ItemType Directory -Force $fresh, $tracked | Out-Null
Push-Location $RepoRoot
try { Invoke-Native $bindgen --library --out-dir $fresh --no-format $built } finally { Pop-Location }

# uniffi-bindgen-cs cannot reference types of another crate: it writes one file
# per crate, each with its own private copy of the converter classes. Merge them:
# all of photoscore.cs, plus every type in models.cs that it does not declare.
function Split-Declaration([string]$Source) {
    $body = $Source.Substring($Source.IndexOf("`nnamespace "))
    $body = $body.Substring($body.IndexOf(";`n") + 2)
    $block = New-Object Text.StringBuilder
    $name = $null
    foreach ($line in $body.Split("`n")) {
        [void]$block.Append($line).Append("`n")
        if (-not $name -and $line -cmatch '^(?:(?:public|internal|static|abstract|sealed|partial)\s+)*(?:class|record|struct|interface|enum)\s+(\w+(?:<[^>]*>)?)') { $name = $Matches[1] }
        # A top level declaration ends at a closing brace in the first column.
        if ($name -and $line -cmatch '^\}') {
            [pscustomobject]@{ Name = $name; Text = $block.ToString() }
            [void]$block.Clear(); $name = $null
        }
    }
    if ($name) { throw "Could not split the generated bindings: $name has no end" }
}
# LF and no trailing blanks, so every machine produces the same bytes.
function Read-Generated([string]$Name) {
    [IO.File]::ReadAllText((Join-Path $fresh $Name)) -replace "`r`n", "`n" -replace "[ `t]+(?=`n)", ''
}
$main = Read-Generated 'photoscore.cs'
$known = @{}
Split-Declaration $main | ForEach-Object { $known[$_.Name] = $true }
$added = @(Split-Declaration (Read-Generated 'models.cs') | Where-Object { -not $known.ContainsKey($_.Name) -and $_.Name -ne 'ModelsMethods' })
if (-not ($added.Name -ccontains 'Asset')) { throw 'The merged bindings lack the Asset type; did the generator output change?' }
$text = $main.TrimEnd() + "`n`n// Types of the models crate, merged by scripts/windows/build-core.ps1.`n" + (-join $added.Text)

$target = Join-Path $tracked 'PhotosCore.g.cs'
$old = if (Test-Path $target) { [IO.File]::ReadAllText($target) -replace "`r`n", "`n" } else { '' }
if ($old -cne $text) {
    if ($CheckBindings) {
        Write-Host 'Stale C# bindings. Run scripts/windows/build-core.ps1 and commit the result.' -ForegroundColor Red
        exit 1
    }
    [IO.File]::WriteAllText($target, $text, (New-Object Text.UTF8Encoding $false))
}
Write-Step "Core ready: $outDir\photoscore.dll"
