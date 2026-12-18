$ErrorActionPreference = 'Continue'
$log = 'C:\Users\admin\Desktop\mactouch\windows\driver\fix3.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== fix3 $(Get-Date -Format o) ===" | Set-Content -Path $log
$col = Get-PnpDevice | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
W ("col01 instance: " + $col.InstanceId + " status=" + $col.Status + " problem=" + $col.Problem)
& pnputil /restart-device "$($col.InstanceId)" 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 4
$d = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
W ("after restart-device: " + $d.Status + " " + $d.Problem)
if ($d.Status -ne 'OK') {
    Disable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
    Start-Sleep -Seconds 2
    Enable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
    Start-Sleep -Seconds 4
    $d = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
    W ("after disable/enable: " + $d.Status + " " + $d.Problem)
}
W ('LowerFilters(prop): ' + (((Get-PnpDeviceProperty -InstanceId $col.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data) -join ','))
$svc = Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -eq 'mactouchpump2' }
if ($svc) { W ('service mactouchpump2: ' + $svc.State + ' start=' + $svc.StartMode) } else { W 'service mactouchpump2: not found' }
$k = 'HKLM:\SYSTEM\CurrentControlSet\Services\mactouchpump2'
if (Test-Path $k) { (Get-Item $k).Property | Where-Object { $_ -match '^D\d+$' } | Sort-Object | ForEach-Object { W ('  ' + $_ + ' = 0x{0:X8}' -f (Get-ItemProperty -Path $k -Name $_).$_) } }
W 'FIX3_DONE'
