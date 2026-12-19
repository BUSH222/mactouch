<#
.SYNOPSIS
  mactouch setup - one-shot installer for the Magic Trackpad 2 macOS-feel layer on Windows.

.DESCRIPTION
  Run from an elevated PowerShell (the script elevates itself if needed; the post-reboot
  continuation task runs it with -Auto):

    powershell -ExecutionPolicy Bypass -File windows\setup.ps1

  What it does (every step is idempotent - rerun it any time):

    1. Turns on kernel test signing (bcdedit /set testsigning on) when it is off.
    2. Creates the self-signed code-signing certificate "CN=mactouch test signing" (10 years)
       and trusts it in LocalMachine\Root + LocalMachine\TrustedPublisher.
    3. Removes Boot Camp's Apple trackpad driver ("Apple Multi-Touch Pro", appletpp*.inf -
       it hides the trackpad's vendor interface and owns the mouse collection).
    4. Builds if needed, then signs: the kernel filter (driver\mactouchpump2.sys + .cat, via
       Inf2Cat + signtool) and, if missing, the user-mode programs (mactouch.exe,
       mactouch_recognizer_test.exe, mactouch_verify.exe).
    5. Installs the filter INF (driver\mactouchpump.inf: LowerFilter on the trackpad's HID
       mouse collection devnode HID\...&0265&Col01) and makes sure that devnode is bound to it
       (restart / disable-enable if needed).
    6. Registers the logon task "mactouch": starts `mactouch.exe run` hidden for the current
       user at every logon (the translation layer).

  If test signing had to be switched on in step 1 (or a reboot is needed to finish the devnode
  binding), the script registers a one-shot SYSTEM task "mactouch-setup-once" that reruns
  itself after the next boot (-Auto) to finish steps 5-6, then stops. Just reboot when told.

  Requirements: Windows 10 x64 (tested: 19044 LTSC "Tiny10" installed by Boot Camp),
  Secure Boot OFF (needed for test signing - legacy BIOS as on this Mac), a paired Magic
  Trackpad 2 (Bluetooth), and for building: MSVC Build Tools 2022 + Windows SDK + WDK
  10.0.26100 (only needed if the binaries in windows\ are not already built).

.PARAMETER Auto
  Internal: used by the post-reboot SYSTEM task. No self-elevation, no user prompts; finishes
  the driver binding and removes the continuation task.
.PARAMETER Reboot
  Restart the computer at the end when a reboot is needed (default: just ask you to reboot).
.PARAMETER NoTask
  Do not register / update the logon task "mactouch".
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File C:\Users\admin\Desktop\mactouch\windows\setup.ps1
#>
param([switch]$Auto, [switch]$Reboot, [switch]$NoTask)

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$drv = Join-Path $here 'driver'
$log = Join-Path $here 'setup.log'

function W($s) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), ($s -join ' ')
    Write-Host $line
    Add-Content -Path $log -Value $line
}

# -- elevation (first run) -------------------------------------------------------------------
if (-not $Auto) {
    $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
        if ($Reboot) { $argList += '-Reboot' }
        if ($NoTask) { $argList += '-NoTask' }
        $p = Start-Process powershell.exe -Verb RunAs -PassThru -ArgumentList $argList
        $p.WaitForExit()
        exit $p.ExitCode
    }
}

Add-Content -Path $log -Value ""
W ("=== mactouch setup {0} Auto={1} ===" -f (Get-Date -Format o), $Auto)
W ("windows folder: " + $here)

$needReboot = $false

# -- 1. test signing -------------------------------------------------------------------------
$bcd = (& bcdedit /enum '{current}' 2>&1 | Out-String)
$testSigning = ($bcd -match 'testsigning\s+Yes')
$sbOn = $false
try { $sbOn = [bool](Confirm-SecureBootUEFI -ErrorAction Stop) } catch { $sbOn = $false }
if ($sbOn) {
    W "WARNING: Secure Boot is ON. Test-signed drivers will not load: disable Secure Boot in the firmware setup (or sign the driver with your own enrolled key)."
}
if ($testSigning) {
    W "test signing: already on"
} else {
    & bcdedit /set testsigning on 2>&1 | ForEach-Object { W ("  bcdedit: " + $_) }
    W "test signing: ENABLED now (takes effect after a reboot)"
    $needReboot = $true
}

# -- 2. certificate --------------------------------------------------------------------------
$subject = 'CN=mactouch test signing'
$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq $subject -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
if (-not $cert) {
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject $subject -KeyAlgorithm RSA -KeyLength 2048 `
        -HashAlgorithm SHA256 -KeyUsage DigitalSignature -KeyExportPolicy Exportable `
        -CertStoreLocation Cert:\LocalMachine\My -NotAfter (Get-Date).AddYears(10)
    W ("certificate: created " + $cert.Thumbprint)
} else {
    W ("certificate: reusing " + $cert.Thumbprint + " (until " + $cert.NotAfter.ToString('yyyy-MM-dd') + ")")
}
$thumb = $cert.Thumbprint
$cer = Join-Path $env:TEMP 'mactouchtest.cer'
Export-Certificate -Cert $cert -FilePath $cer -Force | Out-Null
foreach ($store in 'Root', 'TrustedPublisher') {
    $path = "Cert:\LocalMachine\$store\$thumb"
    if (-not (Test-Path $path)) {
        Import-Certificate -FilePath $cer -CertStoreLocation "Cert:\LocalMachine\$store" | Out-Null
        W ("certificate: trusted in LocalMachine\$store")
    }
}
Remove-Item $cer -ErrorAction SilentlyContinue

# -- 3. remove Boot Camp's Apple trackpad driver ---------------------------------------------
$blocks = ((& pnputil /enum-drivers | Out-String) -split "`r`n`r`n")
$removedBootcamp = $false
foreach ($b in $blocks) {
    $origMatch = [regex]::Match($b, 'Original Name:\s+(\S*appletpp\S*\.inf)')
    $oemMatch = [regex]::Match($b, 'Published Name:\s+(oem\d+\.inf)')
    if ($origMatch.Success -and $oemMatch.Success) {
        $orig = $origMatch.Groups[1].Value
        $oem = $oemMatch.Groups[1].Value
        W ("bootcamp driver: removing " + $oem + " (" + $orig + ")")
        & pnputil /delete-driver $oem /uninstall /force 2>&1 | ForEach-Object { W ("  pnputil: " + $_) }
        $removedBootcamp = $true
    }
}
if (-not $removedBootcamp) { W "bootcamp driver: appletpp (Apple Multi-Touch Pro) not present" }
if (Get-Service -Name appletpp -ErrorAction SilentlyContinue) {
    Stop-Service appletpp -Force -ErrorAction SilentlyContinue
    W "bootcamp driver: stopped leftover service appletpp"
}

# -- 4. build (if needed) + sign -------------------------------------------------------------
$sys = Join-Path $drv 'mactouchpump2.sys'
$src = Join-Path $drv 'mactouchpump.c'
$needBuild = (-not (Test-Path $sys)) -or ((Get-Item $src).LastWriteTime -gt (Get-Item $sys).LastWriteTime)
if ($needBuild) {
    W "building the kernel filter (driver\build.bat)..."
    & cmd /c "`"$(Join-Path $drv 'build.bat')`"" 2>&1 | Select-Object -Last 4 | ForEach-Object { W ("  " + $_) }
    if (-not (Test-Path $sys)) {
        W "ERROR: driver build failed - install MSVC Build Tools 2022 + Windows SDK + WDK 10.0.26100, or place a prebuilt mactouchpump2.sys in driver\"
        exit 1
    }
}
$apps = @(
    @{ exe = 'mactouch.exe'; bat = 'build_mactouch.bat' },
    @{ exe = 'mactouch_recognizer_test.exe'; bat = 'build_recognizer_test.bat' },
    @{ exe = 'mactouch_verify.exe'; bat = 'build_mactouch_verify.bat' }
)
foreach ($a in $apps) {
    $exe = Join-Path $here $a.exe
    if (-not (Test-Path $exe)) {
        W ("building " + $a.exe + " (" + $a.bat + ")...")
        & cmd /c "`"$(Join-Path $here $a.bat)`"" 2>&1 | Select-Object -Last 3 | ForEach-Object { W ("  " + $_) }
        if (-not (Test-Path $exe)) { W ("WARNING: " + $a.exe + " was not built (MSVC Build Tools + SDK needed)") }
    }
}

$kitsBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
$inf2cat = Get-ChildItem $kitsBin -Recurse -Filter inf2cat.exe -ErrorAction SilentlyContinue |
    Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
$signtool = Get-ChildItem $kitsBin -Recurse -Filter signtool.exe -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '\\x64\\' } | Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName
if (-not $inf2cat -or -not $signtool) {
    W "ERROR: Inf2Cat / signtool not found under $kitsBin - install the Windows SDK / WDK 10.0.26100"
    exit 1
}
W ("tools: " + $inf2cat + " | " + $signtool)
& $inf2cat /driver:$drv /os:10_X64 2>&1 | Select-String -Pattern 'Errors|Warnings|complete|Missing' | ForEach-Object { W ("  inf2cat: " + $_.Line) }
& $signtool sign /v /sm /s My /sha1 $thumb /fd sha256 $sys 2>&1 | Select-String -Pattern 'Successfully|Error' | ForEach-Object { W ("  signtool: " + $_.Line) }
& $signtool sign /v /sm /s My /sha1 $thumb /fd sha256 (Join-Path $drv 'mactouchpump2.cat') 2>&1 | Select-String -Pattern 'Successfully|Error' | ForEach-Object { W ("  signtool: " + $_.Line) }

# -- 6. logon task (first run; the interactive admin user is known here) ---------------------
if (-not $Auto -and -not $NoTask) {
    $exe = Join-Path $here 'mactouch.exe'
    if (Test-Path $exe) {
        $who = "$env:USERDOMAIN\$env:USERNAME"
        $runLog = Join-Path $here 'mactouch.log'
        $arg = '-NoProfile -WindowStyle Hidden -Command "& ''{0}'' run --log ''{1}''"' -f $exe, $runLog
        $a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg -WorkingDirectory $here
        $t = New-ScheduledTaskTrigger -AtLogOn -User $who
        # Highest (elevated) on purpose: Windows UIPI blocks SendInput from a medium-integrity
        # process while the foreground window is elevated (Task Manager, regedit, an admin
        # console, ...) - the cursor would freeze until you alt-tab away. Elevated, the
        # engine (same user, same session) may inject input everywhere.
        $p = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive -RunLevel Highest
        $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
            -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
        try {
            Register-ScheduledTask -TaskName 'mactouch' -Action $a -Trigger $t -Principal $p -Settings $s `
                -Description 'mactouch: macOS-feel pointer from the Magic Trackpad 2 (runs at logon)' -Force -ErrorAction Stop | Out-Null
            W ("logon task 'mactouch' registered for " + $who)
        } catch {
            W ("WARNING: could not register the logon task: " + $_.Exception.Message)
        }
    } else {
        W "WARNING: mactouch.exe not built - logon task not registered"
    }
}

# -- 5. install the filter and make sure the trackpad devnode is bound to it -----------------
function Find-Col01 {
    Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
        Where-Object { $_.InstanceId -match '0265' -and $_.InstanceId -match '&COL01' } | Select-Object -First 1
}

if ($needReboot) {
    # test signing is not active yet, the test-signed filter cannot be installed/bound yet
    W "driver install: skipped for now (test signing needs the reboot first)"
} else {
    W "driver install: pnputil /add-driver mactouchpump.inf /install"
    & pnputil /add-driver (Join-Path $drv 'mactouchpump.inf') /install 2>&1 | ForEach-Object { W ("  pnputil: " + $_) }
    Start-Sleep -Seconds 3

    $col = Find-Col01
    if (-not $col) {
        & pnputil /scan-devices 2>&1 | Out-Null
        Start-Sleep -Seconds 3
        $col = Find-Col01
    }
    if (-not $col) {
        W "WARNING: the trackpad's HID mouse collection (HID\...0265&COL01) is not present - is the Magic Trackpad 2 connected and paired?"
    } else {
        $id = $col.InstanceId
        $d = Get-PnpDevice -InstanceId $id
        $lf = (((Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data) -join ',')
        W ("trackpad collection: status=" + $d.Status + " problem=" + $d.Problem + " LowerFilters=[" + $lf + "]")
        if (($lf -notmatch 'mactouchpump2') -or ($d.Status -ne 'OK')) {
            W "trackpad collection: restarting the devnode..."
            & pnputil /restart-device "$id" 2>&1 | ForEach-Object { W ("  pnputil: " + $_) }
            Start-Sleep -Seconds 3
            $d = Get-PnpDevice -InstanceId $id
            if ($d.Status -ne 'OK') {
                W "trackpad collection: disable/enable the devnode..."
                & pnputil /disable-device "$id" 2>&1 | ForEach-Object { W ("  pnputil: " + $_) }
                Start-Sleep -Seconds 2
                & pnputil /enable-device "$id" 2>&1 | ForEach-Object { W ("  pnputil: " + $_) }
                Start-Sleep -Seconds 4
                $d = Get-PnpDevice -InstanceId $id
            }
            $lf = (((Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_LowerFilters' -ErrorAction SilentlyContinue).Data) -join ',')
            W ("trackpad collection after restart: status=" + $d.Status + " problem=" + $d.Problem + " LowerFilters=[" + $lf + "]")
        }
        $svc = Get-CimInstance Win32_SystemDriver -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'mactouchpump2' }
        if ($svc) { W ("filter service mactouchpump2: " + $svc.State + " start=" + $svc.StartMode) }
        if (($d.Status -ne 'OK') -or ($lf -notmatch 'mactouchpump2')) {
            W "driver binding did not complete cleanly - a reboot usually finishes it (setup will finish itself after the boot)"
            $needReboot = $true
        }
    }
}

# -- reboot handling -------------------------------------------------------------------------
if ($needReboot) {
    $setup = Join-Path $here 'setup.ps1'
    $arg = '-NoProfile -ExecutionPolicy Bypass -Command "Start-Sleep -Seconds 25; & ''{0}'' -Auto"' -f $setup
    $a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
    $t = New-ScheduledTaskTrigger -AtStartup
    $p = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    try {
        Register-ScheduledTask -TaskName 'mactouch-setup-once' -Action $a -Trigger $t -Principal $p -Settings $s -Force -ErrorAction Stop | Out-Null
        W "registered the one-shot task 'mactouch-setup-once' (finishes the install after the next boot)"
    } catch {
        W ("WARNING: could not register mactouch-setup-once: " + $_.Exception.Message)
    }
    W "REBOOT REQUIRED - then the setup finishes by itself (or rerun this script)."
    Add-Content -Path $log -Value "SETUP_DONE"
    if ($Reboot) { W "restarting..."; Restart-Computer -Force }
    exit 0
}

# success: drop the continuation task if we are it
if ($Auto) {
    Unregister-ScheduledTask -TaskName 'mactouch-setup-once' -Confirm:$false -ErrorAction SilentlyContinue
    W "removed the one-shot task 'mactouch-setup-once'"
}
W "SETUP COMPLETE - the translation layer starts at logon (task 'mactouch'); run 'mactouch.exe run' to start it now or 'mactouch.exe stop' to stop it and restore the mouse settings."
W "verify tool: mactouch_verify.exe; offline tests: mactouch_recognizer_test.exe selftest windows\replay\<name>.frames.tsv windows\replay\<name>.expected.csv"
W "SETUP_DONE"
exit 0
