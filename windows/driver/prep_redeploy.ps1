# prep_redeploy.ps1 - clean up the broken filter binding and arrange for the new build to be
# signed+installed automatically after the next reboot (the failed driver instance cannot be
# unloaded from memory without a reboot). Run elevated.
$ErrorActionPreference = 'Continue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'prep.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== prep $(Get-Date -Format o) ===" | Set-Content -Path $log

# old one-shot install task from the first attempt
Unregister-ScheduledTask -TaskName 'mactouch-install-once' -Confirm:$false -ErrorAction SilentlyContinue

# drop our driver package / binding so the trackpad is plain inbox after reboot
$enum = (pnputil /enum-drivers | Out-String)
foreach ($b in ($enum -split "`r?`n`r?`n")) {
    if ($b -match 'Original Name:\s+mactouchpump\.inf' -and $b -match 'Published Name:\s+(oem\d+\.inf)') {
        W ("removing package " + $Matches[1])
        & pnputil /delete-driver $Matches[1] /uninstall /force 2>&1 | ForEach-Object { W $_ }
    }
}

# also clear our debug values so stale ones cannot be mistaken for new ones
\$k = 'HKLM:\SYSTEM\CurrentControlSet\Services\mactouchpump'
if (Test-Path $k) {
    (Get-Item $k).Property | Where-Object { $_ -match '^D\d+$' } | ForEach-Object { Remove-ItemProperty -Path $k -Name $_ -ErrorAction SilentlyContinue }
}

# one-shot SYSTEM task: 30 s after boot run deploy.ps1 (sign, add-driver, restart devnode)
$arg = '-NoProfile -ExecutionPolicy Bypass -Command "Start-Sleep -Seconds 30; & ''C:\Users\admin\Desktop\mactouch\windows\driver\deploy.ps1''"'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName 'mactouch-deploy-once' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
W 'registered mactouch-deploy-once'
W 'PREP_DONE'
