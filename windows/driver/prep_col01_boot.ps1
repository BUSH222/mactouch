# prep_col01_boot.ps1 - undo the half-bound state from the failed service swap (the old
# service is marked-for-deletion until a reboot) and register a one-shot SYSTEM task that
# runs col01_install.ps1 after the next boot. Run elevated.
$ErrorActionPreference = 'Continue'
$dir = 'C:\Users\admin\Desktop\mactouch\windows\driver'
$log = Join-Path $dir 'prep_col01.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== prep_col01 $(Get-Date -Format o) ===" | Set-Content -Path $log

# make the next boot clean: no LowerFilters pointing at a not-yet-created service
$col = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
if ($col) {
    $key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($col.InstanceId)\Device Parameters"
    Remove-ItemProperty -Path $key -Name LowerFilters -ErrorAction SilentlyContinue
    W ("removed col01 LowerFilters for a clean boot (" + $key + ")")
}

Unregister-ScheduledTask -TaskName 'mactouch-deploy-once' -Confirm:$false -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'mactouch-install-once' -Confirm:$false -ErrorAction SilentlyContinue

$arg = '-NoProfile -ExecutionPolicy Bypass -Command "Start-Sleep -Seconds 25; & ''C:\Users\admin\Desktop\mactouch\windows\driver\col01_install.ps1''"'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
try {
    Register-ScheduledTask -TaskName 'mactouch-col01-once' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    W 'registered mactouch-col01-once'
} catch { W ('register failed: ' + $_.Exception.Message) }
W 'PREP_COL01_DONE'
