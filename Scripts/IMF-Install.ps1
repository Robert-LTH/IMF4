[cmdletbinding(SupportsShouldProcess=$True)]
Param(
)

#Requires -RunAsAdministrator

#Inititial Settings
$CurrentPath = split-path -parent $MyInvocation.MyCommand.Path
$RootPath = split-path -parent $CurrentPath
$Global:ScriptLogFilePath = "$RootPath\IMF.log"
$XMLFile = "$RootPath\IMF.xml"
$Global:writetoscreen = $true

#Install IMFFuctions
Import-Module IMFFunctions -ErrorAction Stop -WarningAction Stop -Force
Write-Log -Message "Module IMFFunctions imported"

#Inititial Settings
Write-Log -Message "Imagefactory (Hyper-V, MDT-free)"
Write-Log -Message "Logfile is $ScriptLogFilePath"
Write-Log -Message "XMLfile is $XMLFile"

#Read Settings from XML
Write-Log -Message "Reading from $XMLFile"
[xml]$Settings = Get-Content $XMLFile -ErrorAction Stop -WarningAction Stop

$DeploymentShare = [string]$Settings.Settings.Deployment.DeploymentShare
if([string]::IsNullOrEmpty($DeploymentShare) -or $DeploymentShare -eq 'NA'){
    Write-Log -Message "DeploymentShare is not configured, run IMF-Configure.ps1 first" -LogLevel 2
    Return "Fail"
}

#Check for deployshare
if((Test-Path -Path $DeploymentShare) -eq $True){
    Write-Log -Message "$DeploymentShare already exists, will abort" -LogLevel 2
    Return "Fail"
}

#Test
Write-Log -Message "Verifying access to objects"
if((Test-VIAHypervConnection -Computername $Settings.Settings.HyperV.Computername -ISOFolder $Settings.Settings.HyperV.ISOLocation -VMFolder $Settings.Settings.HyperV.VMLocation -VMSwitchName $Settings.Settings.HyperV.SwitchName) -ne $true){
    Write-Log -Message "could not access hyper-v host, hyper-v iso folder, hyper-v vm folder or hyper-v switch" -LogLevel 3
    Return "Fail"
}

$path = ($DeploymentShare | Split-Path)
if((Test-Path $path) -ne $true){
    Write-Log -Message "could not access rootfolder for deployment share, make sure you have access to $path" -LogLevel 2
    Return "Fail"
}

#Create the MDT-free share structure and SMB share (tree + \\COMPUTERNAME\name$)
Write-Log -Message "Creating deployment share at $DeploymentShare"
$ShareUNC = Initialize-ImfDeploymentShare -SharePath $DeploymentShare
Write-Log -Message "Created folder tree and SMB share accessible at $ShareUNC"

#Create the local build account used by builds (imaged machines log on as it)
Write-Log -Message "Creating build account"
$AccountName = [string]$Settings.Settings.Security.BuildAccount.Name
$AccountPassword = [string]$Settings.Settings.Security.BuildAccount.Password
if((Get-LocalUser | Where-Object Name -EQ $AccountName).count -eq 1){
    Write-Log -Message "$AccountName account already exists" -LogLevel 2
}else{
    New-LocalUser -AccountNeverExpires -Description $AccountName -Name $AccountName -UserMayNotChangePassword -PasswordNeverExpires -Password ($AccountPassword | ConvertTo-SecureString -AsPlainText -Force)
}

Return "OK"