$ErrorActionPreference = 'Continue'
$log = 'C:\Users\admin\Desktop\mactouch\windows\driver\fix_service.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== fix_service $(Get-Date -Format o) ===" | Set-Content -Path $log

& sc.exe stop mactouchpump 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 2
& sc.exe query mactouchpump 2>&1 | ForEach-Object { W $_ }
$col = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
$key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($col.InstanceId)\Device Parameters"
W ("LowerFilters reg now: " + (((Get-ItemProperty -Path $key -Name LowerFilters -ErrorAction SilentlyContinue).LowerFilters) -join ','))
W ("col01 status now: " + $col.Status + " " + $col.Problem)

& sc.exe delete mactouchpump 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 2
& sc.exe create mactouchpump type= kernel start= demand binPath= '\SystemRoot\System32\drivers\mactouchpump.sys' DisplayName= 'mactouch pump filter' 2>&1 | ForEach-Object { W $_ }
& sc.exe qc mactouchpump 2>&1 | ForEach-Object { W $_ }

if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
Set-ItemProperty -Path $key -Name LowerFilters -Value @('mactouchpump') -Type MultiString

W 'restarting col01 devnode...'
Disable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 2
Enable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 4
$c2 = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
W ("col01 after: " + $c2.Status + " " + $c2.Problem)
W ('LowerFilters(prop): ' + (((Get-PnpDeviceProperty -InstanceId $c2.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data) -join ','))
$svc = Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -eq 'mactouchpump' }
W ('service: ' + $svc.State + ' start=' + $svc.StartMode)
$k = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\mactouchpump' -ErrorAction SilentlyContinue
if ($k) { $k.PSObject.Properties | Where-Object { $_.Name -match '^D\d+$' } | Sort-Object Name | ForEach-Object { W ('  ' + $_.Name + ' = 0x{0:X8}' -f $_.Value) } }
W 'FIX_DONE'
