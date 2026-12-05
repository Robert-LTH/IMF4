<#
.Synopsis
    ImageFactory 3.2
.DESCRIPTION
    ImageFactory 3.2
.EXAMPLE
    ImageFactoryV3-Build.ps1
.NOTES
    Created:	 2016-11-24
    Version:	 3.1

    Updated:	 2017-02-23
    Version:	 3.2


    Author - Mikael Nystrom
    Twitter: @mikael_nystrom
    Blog   : http://deploymentbunny.com

    Disclaimer:
    This script is provided 'AS IS' with no warranties, confers no rights and 
    is not supported by the author.

.LINK
    http://www.deploymentbunny.com
#>
[cmdletbinding(SupportsShouldProcess=$True)]
Param(
)

#Inititial Settings
$CurrentPath = split-path -parent $MyInvocation.MyCommand.Path
$RootPath = split-path -parent $CurrentPath
$Global:ScriptLogFilePath = "$RootPath\IMF.log"
$XMLFile = "$RootPath\IMF.xml"
$Global:writetoscreen = $true

#Read Settings from XML
Write-Log -Message "Reading from $XMLFile"
[xml]$Settings = Get-Content $XMLFile -ErrorAction Stop -WarningAction Stop

#Deployment share location (plain SMB folder in the MDT-free model)
$DeploymentShare = [string]$Settings.Settings.Deployment.DeploymentShare

#Verify Connection to DeploymentRoot
Write-Log -Message "Verify Connection to DeploymentRoot"
$Result = Test-Path -Path $DeploymentShare
If($Result -ne $true){
    Write-Log -Message "Cannot access $DeploymentShare , will break"
    break
}

#Creating folder
Write-Log -Message "Creating $DeploymentShare\Captures\Archive if needed"
New-Item -ItemType Directory -Path "$DeploymentShare\Captures\Archive" -Force

#Moving files
Write-Log -Message "Moving files from $DeploymentShare\Captures to $DeploymentShare\Captures\Archive"
$WIMs = Get-ChildItem -Path "$DeploymentShare\Captures" -Filter *.wim
foreach($wim in $WIMs){
    Write-Log -Message "Moving $($wim.FullName) to $DeploymentShare\Captures\Archive"
    Move-Item -Path $wim.FullName -Destination "$DeploymentShare\Captures\Archive" -Force
}


Write-Log -Message "Done"
Return "OK"