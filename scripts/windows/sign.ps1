<#
Signs files with the certificate of cert.ps1 and a timestamp, so the signature
stays good after the certificate ends. All signing goes through this script.
The timestamp server receives a hash of the signature, never the file.

Usage: scripts/windows/sign.ps1 <file> [<file> ...]
#>
param([Parameter(Mandatory, ValueFromRemainingArguments)][string[]]$Files)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
$signtool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\signtool.exe" -ErrorAction SilentlyContinue |
    Sort-Object { [version]$_.Directory.Parent.Name } | Select-Object -Last 1
if (-not $signtool) { throw 'signtool.exe not found. Install the "Windows SDK Signing Tools" of the Windows SDK.' }
$thumbprint = & "$PSScriptRoot\cert.ps1"
# signtool looks in your own store unless told to use the one of the machine.
$store = if (Test-Path "Cert:\CurrentUser\My\$thumbprint") { @() } else { @('/sm') }

foreach ($server in 'http://timestamp.digicert.com', 'http://timestamp.sectigo.com', 'http://timestamp.acs.microsoft.com') {
    try { Invoke-Native $signtool.FullName sign /q $store /sha1 $thumbprint /fd SHA256 /tr $server /td SHA256 $Files; $signed = $true; break }
    catch { Write-Host "No signature with ${server}: $_" }
}
if (-not $signed) { throw 'Signing failed.' }
foreach ($file in $Files) {
    $s = Get-AuthenticodeSignature $file
    # A self signed certificate is "not trusted" here, which is expected. A changed file is not.
    if ($s.SignerCertificate.Thumbprint -ne $thumbprint -or -not $s.TimeStamperCertificate -or $s.Status -in 'HashMismatch', 'NotSigned') { throw "$file is not signed correctly: $($s.Status)" }
}
