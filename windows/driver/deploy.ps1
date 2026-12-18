# deploy.ps1 - sign mactouchpump.sys + INF catalog and install the filter package so PnP
# binds it on the trackpad's COL01 devnode. Run elevated (test-signing must be on).
$ErrorActionPreference = 'Continue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'deploy.log'
function W($s) { $s | ForEach-Object { Add-Content -Path $log -Value $_ } }
"=== deploy $(Get-Date -Format o) ===" | Set-Content -Path $log

$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq 'CN=mactouch test signing' -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
if (-not $cert) { W 'NO CERT - run sign.ps1 first'; W 'DEPLOY_DONE'; exit 1 }

# clean manual leftovers so the INF is the only source of truth
$col = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
if ($col) {
    $key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($col.InstanceId)\Device Parameters"
    Remove-ItemProperty -Path $key -Name LowerFilters -ErrorAction SilentlyContinue
    W 'cleared manual LowerFilters value'
}
# remove our previously installed package (unbinds the filter and unloads the driver)
$enum = (pnputil /enum-drivers | Out-String)
foreach ($b in ($enum -split "`r`n`r`n")) {
    if ($b -match 'Original Name:\s+mactouchpump\.inf' -and $b -match 'Published Name:\s+(oem\d+\.inf)') {
        W ("removing old package " + $Matches[1])
        & pnputil /delete-driver $Matches[1] /uninstall /force 2>&1 | ForEach-Object { W $_ }
    }
}
Start-Sleep -Seconds 2
& sc.exe delete mactouchpump 2>&1 | ForEach-Object { W $_ }

$inf2cat = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x86\Inf2Cat.exe'
& $inf2cat /driver:$dir /os:10_X64 2>&1 | ForEach-Object { W $_ }
$signtool = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64\signtool.exe'
& $signtool sign /v /sm /s My /sha1 $cert.Thumbprint /fd sha256 (Join-Path $dir 'mactouchpump.sys') 2>&1 | Select-String -Pattern 'Successfully|Error' | ForEach-Object { W $_.Line }
& $signtool sign /v /sm /s My /sha1 $cert.Thumbprint /fd sha256 (Join-Path $dir 'mactouchpump.cat') 2>&1 | Select-String -Pattern 'Successfully|Error' | ForEach-Object { W $_.Line }

& pnputil /add-driver (Join-Path $dir 'mactouchpump.inf') /install 2>&1 | ForEach-Object { W $_ }
Start-Sleep -Seconds 3

if ($col) {
    $d = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
    W ("col01: status=" + $d.Status + " problem=" + $d.Problem)
    W ('LowerFilters(prop): ' + (((Get-PnpDeviceProperty -InstanceId $col.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data) -join ','))
    if ($d.Status -ne 'OK' -or -not ((Get-PnpDeviceProperty -InstanceId $col.InstanceId -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data)) {
        W 'restarting col01 devnode...'
        Disable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
        Start-Sleep -Seconds 2
        Enable-PnpDevice -InstanceId $col.InstanceId -Confirm:$false 2>&1 | ForEach-Object { W $_ }
        Start-Sleep -Seconds 4
        $d = Get-PnpDevice | Where-Object { $_.InstanceId -eq $col.InstanceId }
        W ("col01 after restart: status=" + $d.Status + " problem=" + $d.Problem)
    }
}
$svc = Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -eq 'mactouchpump' }
W ('service: ' + $svc.State + ' start=' + $svc.StartMode)
$k = 'HKLM:\SYSTEM\CurrentControlSet\Services\mactouchpump'
if (Test-Path $k) { (Get-Item $k).Property | Where-Object { $_ -match '^D\d+$' } | Sort-Object | ForEach-Object { W ('  ' + $_ + ' = 0x{0:X8}' -f (Get-ItemProperty -Path $k -Name $_).$_) } }
W 'DEPLOY_DONE'
