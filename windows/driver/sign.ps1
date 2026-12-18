# sign.ps1 - create (once) the self-signed test code-signing certificate, sign
# mactouchpump.sys and its catalog, trust the certificate for test loading, and turn on
# kernel test-signing. Run elevated. A reboot is required after this for test-signing to
# take effect (Secure Boot is off on this machine, so test-signing is allowed).
$ErrorActionPreference = 'Continue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'sign.log'
function W($s) { $s | ForEach-Object { $_ | Tee-Object -FilePath $log -Append } }
"=== sign $(Get-Date -Format o) ===" | Out-File -FilePath $log -Encoding utf8

$subject = 'CN=mactouch test signing'
$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq $subject -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
if (-not $cert) {
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject $subject -KeyAlgorithm RSA -KeyLength 2048 `
        -HashAlgorithm SHA256 -KeyUsage DigitalSignature -KeyExportPolicy Exportable `
        -CertStoreLocation Cert:\LocalMachine\My -NotAfter (Get-Date).AddYears(3)
    W ("created cert " + $cert.Thumbprint)
}
$thumb = $cert.Thumbprint
$cer = Join-Path $dir 'mactouchtest.cer'
Export-Certificate -Cert $cert -FilePath $cer -Force | Out-Null
Import-Certificate -FilePath $cer -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
Import-Certificate -FilePath $cer -CertStoreLocation Cert:\LocalMachine\TrustedPublisher | Out-Null
W ("cert thumbprint " + $thumb)

$inf2cat = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x86\Inf2Cat.exe'
& $inf2cat /driver:$dir /os:10_X64 2>&1 | ForEach-Object { W $_ }

$signtool = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64\signtool.exe'
& $signtool sign /v /sm /s My /sha1 $thumb /fd sha256 (Join-Path $dir 'mactouchpump.sys') 2>&1 | ForEach-Object { W $_ }
& $signtool sign /v /sm /s My /sha1 $thumb /fd sha256 (Join-Path $dir 'mactouchpump.cat') 2>&1 | ForEach-Object { W $_ }

& bcdedit /set testsigning on 2>&1 | ForEach-Object { W $_ }
& bcdedit /enum '{current}' 2>&1 | Select-String -Pattern 'testsigning|description' | ForEach-Object { W $_.Line }
W "SIGN_DONE"
