# deploy4.ps1 - in-place update: sign + add the bumped INF, let PnP update the COL01 devnode,
# restart it so the new binary loads. Run elevated.
$ErrorActionPreference = 'Continue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'deploy4.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== deploy4 $(Get-Date -Format o) ===" | Set-Content -Path $log

$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq 'CN=mactouch test signing' -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
$inf2cat = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x86\Inf2Cat.exe'
& $inf2cat /driver:$dir /os:10_X64 2>&1 | Select-String -Pattern 'Errors|Warnings|complete|Missing' | ForEach-Object { W $_.Line }
$signtool = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64\signtool.exe'
& $signtool sign /v /sm /s My /sha1 $cert.Thumbprint /fd sha256 (Join-Path $dir 'mactouchpump2.sys') 2>&1 | Select-String -Pattern 'Successfully|Error' | ForEach-Object { W $_.Line }
& $signtool sign /v /sm /s My /sha1 $cert.Thumbprint /fd sha256 (Join-Path $dir 'mactouchpump2.cat') 2>&1 | Select-String -Pattern 'Successfully|Error' | ForEach-Object { W $_.Line }

& pnputil /add-driver (Join-Path $dir 'mactouchpump.inf') /install 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 3

$col = Get-PnpDevice | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
if ($col) {
    $d = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
    W ("col01 before restart: " + $d.Status + " " + $d.Problem)
    & pnputil /restart-device "$($col.InstanceId)" 2>&1 | ForEach-Object { W $_ }
    Start-Sleep -Seconds 3
    $d = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
    if ($d.Status -ne 'OK') {
        W 'disable/enable col01'
        Disable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
        Start-Sleep -Seconds 2
        Enable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
        Start-Sleep -Seconds 4
    }
    $d = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
    W ("col01 after: " + $d.Status + " " + $d.Problem + " inf=" + (Get-PnpDeviceProperty -InstanceId $col.InstanceId -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction SilentlyContinue).Data)
}
$svc = Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -eq 'mactouchpump2' }
if ($svc) { W ('service mactouchpump2: ' + $svc.State + ' start=' + $svc.StartMode) } else { W 'service mactouchpump2: absent' }
Get-ChildItem 'C:\Windows\System32\DriverStore\FileRepository' -Directory | Where-Object { $_.Name -like 'mactouchpump.inf*' } | ForEach-Object {
    W ('store: ' + $_.Name)
    Get-ChildItem $_.FullName | ForEach-Object { W ('   ' + $_.Name + ' ' + $_.Length + ' ' + $_.LastWriteTime) }
}
$live = 'C:\Windows\System32\drivers\mactouchpump2.sys'
if (Test-Path $live) { W ('live sys: ' + (Get-Item $live).Length + ' ' + (Get-Item $live).LastWriteTime + ' md5=' + (Get-FileHash $live -Algorithm MD5).Hash) }
$src = Join-Path $dir 'mactouchpump2.sys'
if (Test-Path $src) { W ('built sys: ' + (Get-Item $src).Length + ' ' + (Get-Item $src).LastWriteTime + ' md5=' + (Get-FileHash $src -Algorithm MD5).Hash) }
$k = 'HKLM:\SYSTEM\CurrentControlSet\Services\mactouchpump2'
if (Test-Path $k) { (Get-Item $k).Property | Where-Object { $_ -match '^D\d+$' } | Sort-Object | ForEach-Object { W ('  ' + $_ + ' = 0x{0:X8}' -f (Get-ItemProperty -Path $k -Name $_).$_) } }
W 'DEPLOY4_DONE'
