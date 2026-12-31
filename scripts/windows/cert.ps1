<#
Finds or creates the self signed code signing certificate of the Windows app.
The private key stays in your Windows certificate store, marked not exportable,
and never touches a file. The public part goes to
build/windows/MySynologyPhotos.cer.

It trusts nothing: see documentation/platforms/windows.md for how to do that on
a PC, and for what it does and does not change.

Usage: scripts/windows/cert.ps1          prints the thumbprint
Set MSP_SIGN_THUMBPRINT to sign with another certificate, such as a bought one.
#>
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\common.ps1"
Import-Module Microsoft.PowerShell.Security, PKI -ErrorAction SilentlyContinue
$subject = 'CN=MySynology Photos (self signed)'

if ($env:MSP_SIGN_THUMBPRINT) {
    $cert = Get-ChildItem Cert:\CurrentUser\My, Cert:\LocalMachine\My | Where-Object Thumbprint -EQ $env:MSP_SIGN_THUMBPRINT | Select-Object -First 1
    if (-not $cert) { throw "No certificate with the thumbprint $env:MSP_SIGN_THUMBPRINT in your certificate store." }
}
else {
    # A month left at least, so a build does not use one that is about to end.
    $cert = Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -eq $subject -and $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date).AddDays(30) } |
        Sort-Object NotAfter -Descending | Select-Object -First 1
}
if (-not $cert) {
    Write-Step 'Creating a self signed code signing certificate, valid for 5 years'
    # The last extension says that it cannot issue other certificates, so a PC
    # that trusts it trusts this app and nothing else.
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject $subject -FriendlyName 'MySynology Photos code signing' `
        -KeyAlgorithm RSA -KeyLength 3072 -HashAlgorithm SHA256 -KeyExportPolicy NonExportable -KeyUsage DigitalSignature `
        -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddYears(5) -TextExtension '2.5.29.19={critical}{text}ca=false'
}
New-Item -ItemType Directory -Force $BuildDir | Out-Null
[IO.File]::WriteAllBytes((Join-Path $BuildDir 'MySynologyPhotos.cer'), $cert.RawData)
$cert.Thumbprint
