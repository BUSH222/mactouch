# install.ps1 - install mactouchpump.sys as a LowerFilter on the Magic Trackpad 2's
# Bluetooth HID devnode and restart that devnode so the filter binds. Run elevated, after
# sign.ps1 + a reboot (test-signing). Idempotent.
$ErrorActionPreference = 'Continue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'install.log'
function W($s) { $s | ForEach-Object { $_ | Tee-Object -FilePath $log -Append } }
"=== install $(Get-Date -Format o) ===" | Out-File -FilePath $log -Encoding utf8

$signature = Get-AuthenticodeSignature (Join-Path $dir 'mactouchpump.sys')
W ("sys signature: " + $signature.Status + " (" + $signature.SignerCertificate.Subject + ")")

& pnputil /add-driver (Join-Path $dir 'mactouchpump.inf') /install 2>&1 | ForEach-Object { W $_ }

$dev = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like 'BTHENUM*{00001124*0265*' -and $_.Class -eq 'HIDClass' } | Select-Object -First 1
if (-not $dev) { W 'trackpad BT HID devnode not found'; W 'INSTALL_DONE'; exit 1 }
W ("devnode: " + $dev.InstanceId + " status=" + $dev.Status)
$lf = (Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data
W ("LowerFilters before restart: " + ($lf -join ','))

W 'restarting devnode (disable, enable)...'
$r = Disable-PnpDevice -InstanceId $dev.InstanceId -Confirm:$false 2>&1
W ("Disable-PnpDevice: " + ($r -join ' '))
Start-Sleep -Seconds 2
$r = Enable-PnpDevice -InstanceId $dev.InstanceId -Confirm:$false 2>&1
W ("Enable-PnpDevice: " + ($r -join ' '))
Start-Sleep -Seconds 4

foreach ($d in (Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like '*0265*' })) {
    W ("  " + $d.Status + " | " + $d.Class + " | " + $d.FriendlyName + " | " + $d.InstanceId)
}
$lf = (Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data
W ("LowerFilters after restart: " + ($lf -join ','))
$svc = Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -eq 'mactouchpump' }
W ("service mactouchpump: state=" + $svc.State + " start=" + $svc.StartMode)
W "INSTALL_DONE"
