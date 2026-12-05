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

#Importing modules
Import-Module IMFFunctions -ErrorAction Stop -WarningAction Stop -Force
Write-Log -Message "Module IMFFunctions imported"

Write-Log -Message "Imagefactory (Hyper-V, MDT-free)"
Write-Log -Message "Logfile is $Log"
Write-Log -Message "XMLfile is $XMLfile"

#Read Settings from XML
Write-Log -Message "Reading from $XMLFile"
[xml]$Settings = Get-Content $XMLFile -ErrorAction Stop -WarningAction Stop

#Get deploymentshare folder
Write-Log -Message "Get Deploymentshare settings"
$DeploymentShare = $Settings.Settings.Deployment.DeploymentShare

#Verify Connection to DeploymentRoot
Write-Log -Message "Verify Connection to DeploymentRoot"
$Result = Test-Path -Path $DeploymentShare
If($Result -ne $true){
    Write-Log -Message "Cannot access $($DeploymentShare) , will break" -LogLevel 2
    Return "Fail"
}

#Get SMB Share
Write-Log -Message "Get SMB Share"
$result = Get-SmbShare | Where-Object Path -EQ $DeploymentShare | Remove-SmbShare -Force -PassThru
Write-Log -Message "Removed file share"

#Get Folder
Write-Log -Message "Get Folder"
$result = Get-Item -Path $DeploymentShare | Remove-Item -Recurse -Force
Write-Log -Message "Removed Folder"
Return "OK"