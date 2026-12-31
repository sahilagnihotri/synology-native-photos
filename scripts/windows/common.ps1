# Shared helpers for the Windows scripts. Dot source this; do not run it.
# Works in Windows PowerShell 5.1 and PowerShell 7.
$RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$BuildDir = Join-Path $RepoRoot 'build\windows'
$WindowsDir = Join-Path $RepoRoot 'platforms\windows'
$RustTarget = 'x86_64-pc-windows-msvc'

function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }

# Run a native program and stop on a non zero exit code. PowerShell does not do
# that by itself. A simple function on purpose: $args passes flags through.
function Invoke-Native {
    $exe, $rest = $args
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $exe @rest } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "$exe failed with exit code $LASTEXITCODE" }
}

# Put cargo on PATH for this process, installing it through setup.ps1 if needed.
function Initialize-Cargo {
    $cargoBin = Join-Path $env:USERPROFILE '.cargo\bin'
    if ((Test-Path $cargoBin) -and ($env:Path -notlike "*$cargoBin*")) { $env:Path = "$cargoBin;$env:Path" }
    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
        Write-Step 'cargo not found, running setup.ps1'
        & "$PSScriptRoot\setup.ps1"
        $env:Path = "$cargoBin;$env:Path"
    }
}
