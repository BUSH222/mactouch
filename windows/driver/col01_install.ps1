# col01_install.ps1 - post-reboot: create the driver service and bind the filter on the
# trackpad's HID mouse collection devnode (HID\...0265&COL01), then restart that devnode.
# Run elevated (the boot task runs it as SYSTEM).
$ErrorActionPreference = 'Continue'
$dir = 'C:\Users\admin\Desktop\mactouch\windows\driver'
$log = Join-Path $dir 'col01_install.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== col01_install $(Get-Date -Format o) ===" | Set-Content -Path $log

& sc.exe delete mactouchpump 2>&1 | ForEach-Object { W $_ }
& sc.exe create mactouchpump type= kernel start= demand binPath= '\SystemRoot\System32\drivers\mactouchpump.sys' DisplayName= 'mactouch pump filter' 2>&1 | ForEach-Object { W $_ }
$k = 'HKLM:\SYSTEM\CurrentControlSet\Services\mactouchpump'
if (Test-Path $k) { (Get-Item $k).Property | Where-Object { $_ -match '^D\d+$' } | ForEach-Object { Remove-ItemProperty -Path $k -Name $_ -ErrorAction SilentlyContinue } }

$col = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
if (-not $col) { W 'COL01 devnode not found'; W 'COL01_INSTALL_DONE'; exit 1 }
W ("col01 devnode: " + $col.InstanceId + " status=" + $col.Status)
$key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($col.InstanceId)\Device Parameters"
if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
Set-ItemProperty -Path $key -Name LowerFilters -Value @('mactouchpump') -Type MultiString

W 'restarting col01 devnode...'
Disable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 2
Enable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 5

$c2 = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
W ("col01 after: " + $c2.Status + " " + $c2.Problem)
W ('LowerFilters(prop): ' + (((Get-PnpDeviceProperty -InstanceId $c2.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data) -join ','))
$svc = Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -eq 'mactouchpump' }
W ('service: ' + $svc.State + ' start=' + $svc.StartMode)
if (Test-Path $k) { (Get-Item $k).Property | Where-Object { $_ -match '^D\d+$' } | Sort-Object | ForEach-Object { W ('  ' + $_ + ' = 0x{0:X8}' -f (Get-ItemProperty -Path $k -Name $_).$_) } }
W 'COL01_INSTALL_DONE'
