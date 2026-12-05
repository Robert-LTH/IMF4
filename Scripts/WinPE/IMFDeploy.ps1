# ============================================================================
# IMFDeploy.ps1 - MDT-free deployment engine (runs inside Windows PE)
#
# Boot flow per VM:
#   1. Read stamped bootstrap info (%SystemDrive%\IMFBootstrap.ini or the ISO's
#      Scripts\WinPE\IMFBootstrap.ini) to locate the deployment share.
#   2. Resolve this machine's identity (BIOS serial number stamped by Hyper-V)
#      and load Config\Base.ini + Config\Images\<Serial>.ini from the share.
#   3. Format/apply the OS offline from Distribution\<OSFolder> with DISM,
#      inject RunOnce post-deployment apps + auto-logon into the offline hive,
#      optionally service features / disable updates.
#   4. Capture the resulting image to Captures\<CaptureFile>.wim (unless
#      DoCapture=no) and stream progress back to Logs\<Serial>.status so the
#      host can poll plain files instead of MDT's REST monitor.
# ============================================================================

$ErrorActionPreference = 'Continue'

# ------------------------------------------------------------ bootstrap ------
$BootstrapCandidates = @(
    "$env:SystemDrive\IMFBootstrap.ini",
    'X:\Scripts\WinPE\IMFBootstrap.ini',
    "$PSScriptRoot\..\..\Template\Bootstrap.ini"
)
$BootstrapFile = $BootstrapCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1

# ------------------------------------------------------------ identity -------
$serial = (Get-WmiObject -Class Win32_BIOS -Namespace root\cimv2 -ErrorAction SilentlyContinue).SerialNumber
if (-not $serial -or -not $serial.Trim()) { $serial = 'Default' }
$script:Identity = $serial.Trim()

function Write-EngineLog {
    param([string]$Message, [ValidateSet('Info','Warn','Error')][string]$Level = 'Info')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:EngineLogPath) { Add-Content -Path $script:EngineLogPath -Value $line -ErrorAction SilentlyContinue }
    Write-Host $line
}

function Set-ImpStatus {
    param([string]$State, [string]$Percent = '', [string]$Message = '')
    if (-not $DeployRoot) { return }
    $content = @"
[Status]
Serial=$($script:Identity)
State=$State
ImageId=$($Cfg['ImageId'])
Percent=$Percent
Message=$($Message -replace '\r|\n',' ')
Updated=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
"@
    try { Set-Content -Path "$DeployRoot\Logs\$($script:Identity).status" -Value $content -ErrorAction Stop }
    catch { Write-EngineLog "Unable to write status file: $_" 'Warn' }
}

function Exit-Engine {
    param([string]$Reason)
    Set-ImpStatus -State 'Error' -Message $Reason
    shutdown /s /t 10
    exit 1
}

# Start a DISM process asynchronously so progress can be polled from the host.
function Start-DismProcess {
    param([string]$Arguments, [string]$Label)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\Dism.exe'
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $buf = New-Object System.Text.StringBuilder
    Write-EngineLog "DISM started: $Label"

    while (-not $proc.HasExited) {
        while ($proc.StandardOutput.Peek() -ge 0) {
            [void]$buf.AppendLine($proc.StandardOutput.ReadLine())
        }
        if ($buf.Length -gt 0) {
            foreach ($l in (($buf.ToString()) -split "`r?`n")) {
                if ($l.Trim()) { Write-EngineLog $l }
            }
            $buf.Clear() | Out-Null
        }
        Start-Sleep -Seconds 10
        Set-ImpStatus -State 'Running' -Message "$Label in progress"
    }

    $out = $proc.StandardOutput.ReadToEnd()
    if ($buf.Length -gt 0) { $out += "`n" + $buf.ToString() }
    $err = $proc.StandardError.ReadToEnd()
    $rc = $proc.ExitCode
    foreach ($l in (($out) -split "`r?`n")) { if ($l.Trim()) { Write-EngineLog $l } }
    if ($err.Trim()) { Write-EngineLog $err 'Warn' }
    Write-EngineLog "DISM exit code $rc for $Label"
    return @{ ExitCode = $rc; Output = $out }
}

function Invoke-Dism {
    param([string]$Arguments, [string]$Label)
    $res = Start-DismProcess -Arguments $Arguments -Label $Label
    if ($res.ExitCode -ne 0) { throw "DISM $Label failed with exit code $($res.ExitCode)" }
}

function Get-IniSection {
    param([string]$Path, [string]$Section = 'Default')
    $result = @{}
    if (-not (Test-Path $Path)) { return $result }
    $inSection = ($Section -eq '*')
    foreach ($line in (Get-Content -Path $Path -ErrorAction SilentlyContinue)) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith(';') -or $t.StartsWith('#')) { continue }
        if ($t -match '^\[(.+)\]$') { $inSection = ($Matches[1] -eq $Section); continue }
        if ($inSection -and $t -match '^([^=]+)=(.*)$') {
            $key = $Matches[1].Trim()
            if (-not $result.ContainsKey($key)) { $result[$key] = $Matches[2].Trim() }
        }
    }
    return $result
}

# ------------------------------------------------------- network mapping ----
if ($BootstrapFile) {
    $Boot = Get-IniSection -Path $BootstrapFile -Section 'Default'
    $DeployRoot = $Boot['DeployRoot']
    if ($DeployRoot) {
        $unc = if ($DeployRoot.StartsWith('\\')) { $DeployRoot } else { '\\' + $DeployRoot.TrimEnd('\') }
        $uid = $Boot['UserID']; $pwd = $Boot['UserPassword']
        if ($uid) { net use "$unc" "/user:$($uid.Trim()) `"$($pwd.Trim())`"" /y *>&1 | Out-String | Write-EngineLog }
        else      { net use "$unc" /y *>&1 | Out-String | Write-EngineLog }
    }
}
if (-not $DeployRoot) { Exit-Engine 'No DeployRoot found in IMFBootstrap.ini' }

$script:EngineLogPath = "$DeployRoot\Logs\$($script:Identity).log"
Set-ImpStatus -State 'Starting'
Write-EngineLog "=== IMF deployment engine (MDT-free) starting, serial $script:Identity ==="

if (-not (Test-Path "$DeployRoot\Config\Base.ini")) {
    Exit-Engine "Deployment share not reachable or Config missing under $DeployRoot"
}
$BaseCfg = Get-IniSection -Path "$DeployRoot\Config\Base.ini" -Section 'Settings'
$imageIni = Get-IniSection -Path "$DeployRoot\Config\Images\$($script:Identity).ini" -Section 'Image'

if ($imageIni.Count -eq 0) {
    Write-EngineLog "Serial '$($script:Identity)' has no per-image config; using Default.ini" 'Warn'
    $imageIni = Get-IniSection -Path "$DeployRoot\Config\Images\Default.ini" -Section 'Image'
}

$Cfg = @{}
foreach ($k in 'ComputerName','ImageId','SourceOSFolder','InstallImageFile','ImageIndex',
                'CaptureFile','DoCapture','EnableWSUS','WindowsFeatures','PostDeploymentApps',
                'ProductKey') {
    $Cfg[$k] = if ($imageIni.ContainsKey($k)) { $imageIni[$k] } else { '' }
}

$DeployShareUnc  = $unc
$AdminPassword   = if ($BaseCfg.ContainsKey('AdminPassword')) { $BaseCfg['AdminPassword'] } else { '' }
$TimeZoneName    = if ($BaseCfg.ContainsKey('TimeZoneName'))  { $BaseCfg['TimeZoneName'] }  else { 'Pacific Standard Time' }

# ------------------------------------------------------------- disk prep -----
# The VM's only attached disk is the fresh VHD. Pick it (skip anything that is
# marked boot/system) and lay out a single NTFS partition lettered T:.
$targetDisk = $null
try {
    $candidateDisks = @(Get-Disk -ErrorAction Stop | Where-Object { $_.IsBoot -eq $false -and $_.IsSystem -eq $false })
    if ($candidateDisks.Count -gt 0) { $targetDisk = $candidateDisks | Select-Object -First 1 }
} catch { Write-EngineLog "Get-Disk unavailable, using disk 0" 'Warn' }
if (-not $targetDisk) { Exit-Engine 'No candidate target disk found in WinPE' }

$partitionScript = @"
select disk $($targetDisk.Number)
clean
create partition primary
format fs=ntfs quick label="Windows"
assign letter=T
exit
"@
$dpFile = "$env:TEMP\dp_imf.txt"
$partitionScript | Out-File -FilePath $dpFile -Encoding ASCII
$out = & diskpart /s $dpFile 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) { Exit-Engine "Disk preparation failed: `n$($out.Trim())" }
New-Item -ItemType Directory -Path 'Y:\Temp' -Force | Out-Null
Write-EngineLog "Prepared target disk $($targetDisk.Number) as T:"

# ---------------------------------------------------------- apply OS ---------
# InstallImageFile is normally a relative file under Distribution\<SourceOSFolder>,
# but it may also be an absolute path (used by IMF-VerifyBuild against Captures\*.wim).
$installFile = [string]$Cfg['InstallImageFile']
if ([System.IO.Path]::IsPathRooted($installFile)) { $wimPath = $installFile }
else { $wimPath = "$DeployRoot\Distribution\$($Cfg['SourceOSFolder'])\$installFile" }
if (-not (Test-Path $wimPath)) { Exit-Engine "Source image not found: $wimPath" }

Set-ImpStatus -State 'Applying' -Message "Applying $($Cfg['InstallImageFile']) index $($Cfg['ImageIndex']) to T:"
try { Invoke-Dism -Label 'Apply OS image' -Arguments "/Apply-Image /ImageFile:`"$wimPath`" /Index:$($Cfg['ImageIndex']) /ApplyDir:T:\ /ScratchDir:Y:\Temp /LogPath:T:\Windows\IMFdism.log" }
catch { Exit-Engine $_.Exception.Message }

# -------------------------------------------------- offline app injection ----
$appsDir = 'T:\IMFApps'
New-Item -ItemType Directory -Path $appsDir -Force | Out-Null

$appList = @()
if ($Cfg['PostDeploymentApps']) {
    foreach ($app in ($Cfg['PostDeploymentApps'] -split ';')) {
        $app = $app.Trim(); if (-not $app) { continue }
        $src = "$DeployRoot\Apps\$($app.Trim())"
        if (Test-Path $src) { Copy-Item $src -Destination $appsDir -Force; $appList += $app }
        else { Write-EngineLog "Post-deployment app not found on share: $app" 'Warn' }
    }
}

$cmdLines = ''
foreach ($app in $appList) {
    $ext = [IO.Path]::GetExtension($app.ToLower())
    if ($ext -eq '.ps1') { $cmdLines += "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0$($app)`"`r`n" }
    else                 { $cmdLines += "cscript.exe //nologo `"%~dp0$($app)`"`r`n" }
}
Set-Content -Path "$appsDir\_runonce.cmd" -Value @"
@echo off
cd /d %SystemDrive%\IMFApps
$cmdLines
shutdown /s /t 5
"@ -Encoding ASCII

if ($Cfg['ProductKey']) { Write-EngineLog "Product key configured for $($Cfg['ImageId']) (passed to setup on first run)" }
Set-Content -Path "$appsDir\TimeZone.txt"   -Value $TimeZoneName -Encoding ASCII
Set-Content -Path "$appsDir\ProductKey.txt" -Value "$($Cfg['ProductKey'])" -Encoding ASCII

# RunOnce + auto-logon in the offline SOFTWARE hive
reg load HKLM\IMFIMAGE 'T:\Windows\System32\config\SOFTWARE' *>&1 | Out-String | Write-EngineLog
reg add 'HKLM\IMFIMAGE\Microsoft\Windows\CurrentVersion\RunOnce' /v IMFApps /t REG_SZ /d 'C:\Windows\System32\cmd.exe /c C:\IMFApps\_runonce.cmd' /f *>&1 | Out-Null
$wl = 'HKLM\IMFIMAGE\Microsoft\Windows NT\CurrentVersion\Winlogon'
reg add $wl /v AutoAdminLogon /t REG_SZ /d '1' /f *>&1 | Out-Null
if ($AdminPassword) {
    reg add $wl /v DefaultUserName /t REG_SZ /d "$($BaseCfg['BuildAccountName'])" /f *>&1 | Out-Null
    reg add $wl /v DefaultPassword /t REG_SZ /d "$AdminPassword" /f *>&1 | Out-Null
}
reg unload HKLM\IMFIMAGE *>&1 | Out-String | Write-EngineLog

# -------------------------------------------------- offline servicing --------
if ($Cfg['WindowsFeatures']) {
    foreach ($feat in ($Cfg['WindowsFeatures'] -split ';')) {
        $feat = $feat.Trim(); if (-not $feat) { continue }
        try { Invoke-Dism -Label "Enable feature $feat" -Arguments "/Image:T:\ /Enable-Feature /FeatureName:$($feat) /All" }
        catch { Write-EngineLog "Feature $feat could not be enabled offline: $_" 'Warn' }
    }
}
if ($Cfg['EnableWSUS'] -eq 'no') {
    reg load HKLM\IMFIMG2 'T:\Windows\System32\config\SOFTWARE' *>&1 | Out-Null
    reg add 'HKLM\IMFIMG2\Policies\Microsoft\Windows\WindowsUpdate' /v DisableWindowsUpdateAccess /t REG_DWORD /d 1 /f *>&1 | Out-Null
    reg unload HKLM\IMFIMG2 *>&1 | Out-Null
    Write-EngineLog 'Windows Update access disabled offline per configuration (EnableWSUS=no)'
}

bcdboot T:\Windows /s T: *>&1 | Out-String | Write-EngineLog

# ------------------------------------------------------------- capture -------
if ($Cfg['DoCapture'] -ne 'no') {
    $capturePath = "$DeployRoot\Captures\$($Cfg['CaptureFile'])"
    Set-ImpStatus -State 'Capturing' -Message "Capturing to $($Cfg['CaptureFile'])"
    try { Invoke-Dism -Label 'Capture image' -Arguments "/Capture-Image /ImageFile:`"$capturePath`" /DriveLetter:T: /Name:$($Cfg['ComputerName']) /Description:$($Cfg['ImageId']) /Compress:fast /CheckIntegrity /LogPath:T:\Windows\IMFcapture.log" }
    catch { Exit-Engine $_.Exception.Message }
} else {
    Write-EngineLog 'DoCapture=no, skipping capture (TestMode)'
}

Write-EngineLog "=== Deployment finished successfully: $($Cfg['ImageId']) ==="
Set-ImpStatus -State 'Completed' -Percent '100'
shutdown /s /t 10