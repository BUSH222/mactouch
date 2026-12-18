# deploy2.ps1 - fresh install of the filter as package/service "mactouchpump2" (new names so
# the pending-deletion service "mactouchpump" from the earlier attempt does not block it).
# Removes and rescans the COL01 devnode first so its PnP config is clean, then installs the
# INF. Run elevated (test-signing on).
$ErrorActionPreference = 'Continue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'deploy2.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== deploy2 $(Get-Date -Format o) ===" | Set-Content -Path $log

$col = Get-PnpDevice | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
if ($col) {
    W ("removing col01 devnode " + $col.InstanceId)
    & pnputil /remove-device "$($col.InstanceId)" 2>&1 | ForEach-Object { W $_ }
    Start-Sleep -Seconds 2
}
& pnputil /scan-devices 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 3
$col = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
if (-not $col) { W 'col01 devnode not re-enumerated'; W 'DEPLOY2_DONE'; exit 1 }
W ("col01 fresh: " + $col.Status + " " + $col.Problem + " LowerFilters=[" + (((Get-PnpDeviceProperty -InstanceId $col.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data) -join ',') + "]")

$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq 'CN=mactouch test signing' -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
if (-not $cert) { W 'NO CERT'; W 'DEPLOY2_DONE'; exit 1 }
$inf2cat = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x86\Inf2Cat.exe'
& $inf2cat /driver:$dir /os:10_X64 2>&1 | Select-String -Pattern 'Errors|Warnings|None|complete|Missing' | ForEach-Object { W $_.Line }
$signtool = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64\signtool.exe'
& $signtool sign /v /sm /s My /sha1 $cert.Thumbprint /fd sha256 (Join-Path $dir 'mactouchpump2.sys') 2>&1 | Select-String -Pattern 'Successfully|Error' | ForEach-Object { W $_.Line }
& $signtool sign /v /sm /s My /sha1 $cert.Thumbprint /fd sha256 (Join-Path $dir 'mactouchpump2.cat') 2>&1 | Select-String -Pattern 'Successfully|Error' | ForEach-Object { W $_.Line }

& pnputil /add-driver (Join-Path $dir 'mactouchpump.inf') /install 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 4

$d = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
W ("col01 after install: " + $d.Status + " " + $d.Problem)
W ('LowerFilters(prop): ' + (((Get-PnpDeviceProperty -InstanceId $col.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data) -join ','))
$svc = Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -eq 'mactouchpump2' }
if ($svc) { W ('service mactouchpump2: ' + $svc.State + ' start=' + $svc.StartMode) } else { W 'service mactouchpump2: not found' }
$k = 'HKLM:\SYSTEM\CurrentControlSet\Services\mactouchpump2'
if (Test-Path $k) { (Get-Item $k).Property | Where-Object { $_ -match '^D\d+$' } | Sort-Object | ForEach-Object { W ('  ' + $_ + ' = 0x{0:X8}' -f (Get-ItemProperty -Path $k -Name $_).$_) } }
W 'DEPLOY2_DONE'
