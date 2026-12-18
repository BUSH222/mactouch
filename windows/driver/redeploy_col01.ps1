# redeploy_col01.ps1 - move the filter from the BTHENUM devnode to the HID mouse collection
# devnode (HID\...0265&COL01) as a plain LowerFilters entry (no INF needed), with the driver
# service created directly. Run elevated. Test-signing must already be on (it is).
$ErrorActionPreference = 'Continue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'redeploy.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== redeploy_col01 $(Get-Date -Format o) ===" | Set-Content -Path $log

# drop the one-shot boot tasks from the earlier attempts
foreach ($t in 'mactouch-deploy-once','mactouch-install-once') {
    try { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction Stop; W "removed task $t" } catch {}
}

# remove the old INF-based package (BTHENUM binding)
$enum = (pnputil /enum-drivers | Out-String)
foreach ($b in ($enum -split "`r?`n`r?`n")) {
    if ($b -match 'Original Name:\s+mactouchpump\.inf' -and $b -match 'Published Name:\s+(oem\d+\.inf)') {
        W ("removing old package " + $Matches[1])
        & pnputil /delete-driver $Matches[1] /uninstall /force 2>&1 | ForEach-Object { W $_ }
    }
}
Start-Sleep -Seconds 2

# make sure the BTHENUM HID devnode no longer lists our filter
$parent = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like 'BTHENUM*{00001124*0265*' } | Select-Object -First 1
if ($parent) {
    $key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($parent.InstanceId)\Device Parameters"
    $lf = (Get-ItemProperty -Path $key -Name LowerFilters -ErrorAction SilentlyContinue).LowerFilters
    W ("parent LowerFilters before: " + ($lf -join ','))
    if ($lf -contains 'mactouchpump') {
        $new = @($lf | Where-Object { $_ -ne 'mactouchpump' })
        if ($new.Count -eq 0) { Remove-ItemProperty -Path $key -Name LowerFilters -ErrorAction SilentlyContinue }
        else { Set-ItemProperty -Path $key -Name LowerFilters -Value $new -Type MultiString }
        W 'parent LowerFilters cleaned; restarting parent devnode'
        Disable-PnpDevice -InstanceId $parent.InstanceId -Confirm:$false -ErrorAction SilentlyContinue 2>&1 | Out-Null
        Start-Sleep -Seconds 2
        Enable-PnpDevice -InstanceId $parent.InstanceId -Confirm:$false -ErrorAction SilentlyContinue 2>&1 | Out-Null
        Start-Sleep -Seconds 3
    }
}

# sign the freshly built sys (test cert from sign.ps1)
$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq 'CN=mactouch test signing' -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
if (-not $cert) { W 'NO CERT'; W 'REDEPLOY_DONE'; exit 1 }
$signtool = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64\signtool.exe'
& $signtool sign /v /sm /s My /sha1 $cert.Thumbprint /fd sha256 (Join-Path $dir 'mactouchpump.sys') 2>&1 | Select-String -Pattern 'Successfully|Error|SignTool' | ForEach-Object { W $_.Line }

# make sure the old service is gone, then install file + service by hand
& sc.exe delete mactouchpump 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 2
Copy-Item (Join-Path $dir 'mactouchpump.sys') 'C:\Windows\System32\drivers\mactouchpump.sys' -Force
W ("copied sys, length " + (Get-Item 'C:\Windows\System32\drivers\mactouchpump.sys').Length)
& sc.exe create mactouchpump type= kernel start= demand binPath= '\SystemRoot\System32\drivers\mactouchpump.sys' DisplayName= 'mactouch pump filter' 2>&1 | ForEach-Object { W $_ }
$k = 'HKLM:\SYSTEM\CurrentControlSet\Services\mactouchpump'
if (Test-Path $k) { (Get-Item $k).Property | Where-Object { $_ -match '^D\d+$' } | ForEach-Object { Remove-ItemProperty -Path $k -Name $_ -ErrorAction SilentlyContinue } }

# bind on the trackpad's HID mouse collection devnode
$col = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
if (-not $col) { W 'COL01 devnode not found'; W 'REDEPLOY_DONE'; exit 1 }
W ("col01 devnode: " + $col.InstanceId + " status=" + $col.Status)
$key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($col.InstanceId)\Device Parameters"
if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
$lf = (Get-ItemProperty -Path $key -Name LowerFilters -ErrorAction SilentlyContinue).LowerFilters
W ("col01 LowerFilters before: " + ($lf -join ','))
$new = @($lf | Where-Object { $_ }) + @('mactouchpump') | Select-Object -Unique
Set-ItemProperty -Path $key -Name LowerFilters -Value $new -Type MultiString
W ("col01 LowerFilters set: " + ($new -join ','))

W 'restarting col01 devnode...'
Disable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 2
Enable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 4

foreach ($d in (Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like '*0265*' } | Sort-Object Class)) {
    W ("  " + $d.Status + " | " + $d.Class + " | " + $d.FriendlyName + " | " + $d.InstanceId)
}
$svc = Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -eq 'mactouchpump' }
W ("service state: " + $svc.State)
$d2 = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
W ("col01 status=" + $d2.Status + " problem=" + $d2.Problem)
W 'REDEPLOY_DONE'
