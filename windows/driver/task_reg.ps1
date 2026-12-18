$ErrorActionPreference = 'Continue'
$log = 'C:\Users\admin\Desktop\mactouch\windows\driver\task_reg.log'
"=== task_reg $(Get-Date -Format o) ===" | Set-Content -Path $log
$arg = '-NoProfile -ExecutionPolicy Bypass -Command "Start-Sleep -Seconds 30; & ''C:\Users\admin\Desktop\mactouch\windows\driver\deploy.ps1''"'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
try {
    Register-ScheduledTask -TaskName 'mactouch-deploy-once' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    "registered ok" | Add-Content -Path $log
} catch {
    ("register failed: " + $_.Exception.Message) | Add-Content -Path $log
}
Get-ScheduledTask -TaskName 'mactouch-deploy-once' -ErrorAction SilentlyContinue | ForEach-Object { ("task: " + $_.TaskName + " " + $_.State) | Add-Content -Path $log }
"TASK_DONE" | Add-Content -Path $log
