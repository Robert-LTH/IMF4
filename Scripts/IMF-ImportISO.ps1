<#
.Synopsis
    Imports a Windows ISO into the MDT-free deployment share (Distribution\<OSFolder>).
.DESCRIPTION
    Mounts the given ISO, copies its source .wim files to <DeploymentShare>\Distribution\<OSFolder>,
    enumerates each WIM with DISM /Get-ImageInfo and writes an import manifest to
    <DeploymentShare>\Config\ImportManifest.ini. IMF-Build / IMF-VerifyBuild read that manifest
    to create one build VM per image index. Replaces the old MDT Deployment Workbench imports
    (Operating Systems, Packages, Selection Profiles, Task Sequences).
.NOTES
    Disclaimer: This script is provided 'AS IS' with no warranties, confers no rights and
    is not supported by the author.

.LINK
    http://www.deploymentbunny.com
#>

[cmdletbinding(SupportsShouldProcess=$True)]
Param(
    $ISOImage,
    $OSFolder,
    $OrgName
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

#Read Settings from XML
Write-Log -Message "Reading from $XMLFile"
[xml]$Settings = Get-Content $XMLFile -ErrorAction Stop -WarningAction Stop

#Verify path to ISO
Write-Log -Message "Verify path to $ISOImage"
$Result = Test-Path -Path $ISOImage
If($Result -ne $true){
    Write-Log -Message "Cannot access $ISOImage , will break"
    Return "Fail"
    Exit
}

#Verify Connection to DeploymentRoot (create the MDT-free share tree if needed)
Write-Log -Message "Verify Connection to DeploymentRoot"
$Root = $Settings.Settings.Deployment.DeploymentShare
If([string]::IsNullOrEmpty($Root)){
    Write-Log -Message "No deployment share configured, run IMF-Configure.ps1 first , will break"
    Return "Fail"
    Exit
}
Write-Log -Message "Ensuring deployment share tree exists at $Root"
$null = Initialize-ImfDeploymentShare -SharePath $Root
$Result = Test-Path -Path $Root
If($Result -ne $true){
    Write-Log -Message "Cannot access $Root , will break"
    Return "Fail"
    Exit
}

#Check if folder already exists
Write-Log -Message "Checking if $OSFolder already exists"
$DestFolder = "$Root\Distribution\$OSFolder"
$Result = Test-Path -Path $DestFolder
If($Result -eq $true){
    Write-Log -Message "$OSFolder already exists , will break"
    Return "Fail"
    Exit
}

#Mount the ISO and stage its source WIMs
Write-Log -Message "Working on $ISOImage"
$DiskImage = Mount-DiskImage -ImagePath $ISOImage -PassThru -ErrorAction Stop
Write-Log -Message "Succesfully mounted $($DiskImage.ImagePath)"

try {
    $SourceRoot = "$(($DiskImage | Get-Volume).DriveLetter):\"

    # Copy source WIMs into the distribution folder (boot media is not an OS image)
    New-Item -Path $DestFolder -ItemType Directory -Force | Out-Null
    $WimFiles = @(Get-ChildItem -Path "$SourceRoot\Sources" -Filter *.wim -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^boot' })
    if ($WimFiles.Count -eq 0) {
        Write-Log -Message "No importable .wim files found under $SourceRoot\Sources , will break"
        Return "Fail"
        Exit
    }
    Foreach($Wim in $WimFiles){
        Copy-Item -Path $Wim.FullName -Destination (Join-Path $DestFolder $Wim.Name) -Force
    }
}
finally {
    $Return = Dismount-DiskImage -ImagePath $DiskImage.ImagePath -PassThru
    Write-Log -Message "Succesfully dismounted $($Return.ImagePath)"
}

#Enumerate images with DISM and build the manifest consumed by Build/VerifyBuild
$ManifestSections = [ordered]@{}
foreach($WimFile in $WimFiles){
    $WimPath = Join-Path -Path $DestFolder -ChildPath $WimFile.Name
    Write-Log -Message "Enumerating images in $($WimFile.Name)"
    $RawInfo = & dism.exe /Get-ImageInfo /ImageFile:"$WimPath" 2>&1 | Out-String

    # Split into one block per image, parse Name/Index/Description
    $Blocks = ($RawInfo -split '(?m)^--------------') | Where-Object { $_.Trim() }
    Foreach($Block in $Blocks){
        $ImageIndex = if ($Block -match '(?m)^\s*Index\s*:\s*(\d+)')   { [int]$Matches[1] } else { continue }
        $ImageName  = if ($Block -match '(?m)^\s*Name\s*:\s*(.+)')     { $Matches[1].Trim() } else { '' }
        $Desc       = if ($Block -match '(?m)^\s*Description\s*:\s*(.+)') { $Matches[1].Trim() } else { '' }
        if ($ImageName -notmatch 'Windows') { continue }

        if ($Desc -like '*Windows Server*') { $IsServer = 'yes' } else { $IsServer = 'no' }

        $Id = "$OSFolder-$ImageIndex"
        Write-Log -Message "Found image: $Id = '$ImageName'"

        $ManifestSections[$Id] = [ordered]@{
            SourceOSFolder   = $OSFolder
            InstallImageFile = $WimFile.Name
            ImageIndex       = $ImageIndex.ToString()
            ImageName        = $ImageName
            IsServer         = $IsServer
            OrgName          = $OrgName
        }
    }
}

if ($ManifestSections.Count -eq 0) {
    Write-Log -Message "No Windows images found in $OSFolder , will break"
    Return "Fail"
    Exit
}

# Merge (or create) the manifest so repeated imports of different ISOs accumulate.
$ManifestPath = "$Root\Config\ImportManifest.ini"
$ExistingSections = Read-ImfIniFile -Path $ManifestPath
$AllSections = [ordered]@{}
if ($ExistingSections) {
    Foreach($Key in $ExistingSections.Keys){ $AllSections[$Key] = $ExistingSections[$Key] }
}
Foreach($Key in $ManifestSections.Keys){ $AllSections[$Key] = $ManifestSections[$Key] }

Write-ImfIniFile -Path $ManifestPath -Sections $AllSections -Comment @(
    'Import manifest written by IMF-ImportISO (MDT-free). One section per importable Windows image.',
    'Consumed by IMF-Build and IMF-VerifyBuild.'
)
Write-Log -Message "Succesfully wrote $($ManifestSections.Count) image entries to $ManifestPath"

Return "OK"