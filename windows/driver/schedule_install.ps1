# schedule_install.ps1 - run once at next boot (as SYSTEM, elevated): waits 25 s for the
# Bluetooth stack to come up, then runs install.ps1 (adds the driver and restarts the
# trackpad's BT HID devnode so mactouchpump binds). Needed because test-signing only takes
# effect after a reboot, and this way the install needs no UAC prompt after the reboot.
$ErrorActionPreference = 'Stop'
$log = 'C:\Users\admin\Desktop\mactouch\windows\driver\schedule.log'
"=== schedule $(Get-Date -Format o) ===" | Set-Content -Path $log
$arg = '-NoProfile -ExecutionPolicy Bypass -Command "Start-Sleep -Seconds 25; & ''C:\Users\admin\Desktop\mactouch\windows\driver\install.ps1''"'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName 'mactouch-install-once' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
"registered mactouch-install-once" | Add-Content -Path $log
Get-ScheduledTask -TaskName 'mactouch-install-once' | Format-List TaskName,State | Out-String | Add-Content -Path $log
