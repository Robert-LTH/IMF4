[cmdletbinding(SupportsShouldProcess=$True)]
Param(
    # Optional wim to use instead of Deployment.PEBootImage from IMF.xml
    [string]$BootWim = ""
)

#Requires -RunAsAdministrator
# Requires Windows ADK: the PE boot image must be a winpeshl-launchable WinPE build
# (e.g. created by MakeWinPEMedia), or pass your own via -BootWim. This script only
# injects the IMF engine files into it with DISM.

#Inititial Settings
$CurrentPath = split-path -parent $MyInvocation.MyCommand.Path
$RootPath = split-path -parent $CurrentPath
$Global:ScriptLogFilePath = "$RootPath\IMF.log"
$XMLFile = "$RootPath\IMF.xml"
$Global:writetoscreen = $true

Import-Module IMFFunctions -ErrorAction Stop -WarningAction Stop -Force
Write-Log -Message "Module IMFFunctions imported"

#Read Settings from XML
[xml]$Settings = Get-Content $XMLFile -ErrorAction Stop -WarningAction Stop

$WinPEScripts = Join-Path -Path (Join-Path -Path $RootPath -ChildPath 'Scripts') -ChildPath 'WinPE'

if([string]::IsNullOrEmpty($BootWim)){
    $BootWim = [string]$Settings.Settings.Deployment.PEBootImage
}
if([string]::IsNullOrEmpty($BootWim) -or (Test-Path -Path $BootWim) -ne $true){
    Write-Log -Message "Boot image not found: $BootWim" -LogLevel 3
    Return "Fail"
}

$DeploymentShare = [string]$Settings.Settings.Deployment.DeploymentShare
if([string]::IsNullOrEmpty($DeploymentShare)){
    Write-Log -Message "DeploymentShare is not configured, run IMF-Configure.ps1 first" -LogLevel 2
    Return "Fail"
}
$ShareName = (Split-Path -Path $DeploymentShare -Leaf) + '$'

#Prepare mount point and a copy of the engine files for injection
$MountDir = Join-Path -Path $env:TEMP -ChildPath ("IMFBoot_" + [Guid]::NewGuid().ToString('N'))

try{
    Write-Log -Message "Mounting $BootWim"
    $Result = & dism.exe /Mount-Image /ImageFile:"$BootWim" /Index:1 /MountDir:"$MountDir" 2>&1
    if($LASTEXITCODE -ne 0){
        Write-Log -Message "Failed to mount boot image" -LogLevel 3
        Write-Log -Message ($Result | Out-String) -LogLevel 4
        return "Fail"
    }

    #Inject the WinPE engine, its launcher and bootstrap config into the image
    New-Item -Path (Join-Path -Path $MountDir -ChildPath 'Scripts') -ItemType Directory -Force | Out-Null
    New-Item -Path (Join-Path -Path $MountDir -ChildPath 'Scripts\WinPE') -ItemType Directory -Force | Out-Null
    Copy-Item -Path "$WinPEScripts\IMFDeploy.ps1" -Destination (Join-Path -Path $MountDir -ChildPath 'Scripts\WinPE\IMFDeploy.ps1') -Force
    Copy-Item -Path "$WinPEScripts\RunEngine.cmd" -Destination (Join-Path -Path $MountDir -ChildPath 'Scripts\WinPE\RunEngine.cmd') -Force
    Copy-Item -Path "$WinPEScripts\winpeshl.ini" -Destination (Join-Path -Path $MountDir -ChildPath 'Windows\System32\winpeshl.ini') -Force

    #Bootstrap so the engine knows where to find the deployment share when booted from X:
    @"
[Default]
DeployRoot=\\$env:COMPUTERNAME\$ShareName\

"@ | Out-File -FilePath (Join-Path -Path $MountDir -ChildPath 'Scripts\WinPE\IMFBootstrap.ini') -Encoding Ascii -Force

    Write-Log -Message "Committing image changes"
    $Result = & dism.exe /Commit-Image /MountDir:"$MountDir" 2>&1
    if($LASTEXITCODE -ne 0){
        Write-Log -Message "Failed to commit boot image, unmounting" -LogLevel 3
        Write-Log -Message ($Result | Out-String) -LogLevel 4
        & dism.exe /Unmount-Image /MountDir:"$MountDir" /Discard | Out-Null
        return "Fail"
    }

    Write-Log -Message "Boot image updated with IMF engine"
}
finally{
    if(Test-Path -Path $MountDir){
        & dism.exe /Unmount-Image /MountDir:"$MountDir" /Commit 2>&1 | Out-Null
    }
    Remove-Item -Path $MountDir -Recurse -Force -ErrorAction SilentlyContinue
}

Return "OK"