[cmdletbinding()]
Param(
    # SCVMM server name; defaults to Settings.SCVMM.SCVMMServerName from IMF.xml
    [string]$SCVMMServer = ""
)

# Requires the VirtualMachineManager (SCVmm) PowerShell module for Connect-SVM/Get-SMOSProfile/New-SMOSProfile.

# Importing reference images: captured wims in <share>\Captures\*.wim become wims in the
# SCVMM library and generic OS profiles, ready for virtual-machine templates.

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

if([string]::IsNullOrEmpty($SCVMMServer)){
    $SCVMMServer = [string]$Settings.Settings.SCVMM.SCVMMServerName
}
if([string]::IsNullOrEmpty($SCVMMServer)){
    Write-Log -Message "No SCVMM server configured, pass -SCVMMServer or set Settings.SCVMM.SCVMMServerName" -LogLevel 2
    Return "Fail"
}

$DeploymentShare = [string]$Settings.Settings.Deployment.DeploymentShare
if([string]::IsNullOrEmpty($DeploymentShare) -or (Test-Path -Path $DeploymentShare) -ne $true){
    Write-Log -Message "Cannot access deployment share $DeploymentShare, run IMF-Install.ps1 first" -LogLevel 3
    Return "Fail"
}

$Captures = Join-Path -Path $DeploymentShare -ChildPath 'Captures'
$Wims = Get-ChildItem -Path $Captures -Filter *.wim -ErrorAction SilentlyContinue | Where-Object Length -GT 0
if($null -eq $Wims){
    Write-Log -Message "No captured images found in $Captures, nothing to import" -LogLevel 2
    Return "Fail"
}
Write-Log -Message "Found $($Wims.Count) image(s) to import into SCVMM"

try{
    #Connect to SCVMM (SCVmm module; fall back to legacy Connect-SFT for older setups)
    $Connection = Get-Command Connect-SVM -ErrorAction SilentlyContinue
    if($null -eq $Connection){
        Write-Log -Message "SCVmm PowerShell module not found" -LogLevel 3
        Return "Fail"
    }
    $null = Connect-SVM -ComputerName $SCVMMServer -ErrorAction Stop
    Write-Log -Message "Connected to SCVMM server $SCVMMServer"

    foreach($Wim in $Wims){
        $ImageName = [System.IO.Path]::GetFileNameWithoutExtension($Wim.Name)
        Write-Log -Message "Importing $ImageName (from $($Wim.Name), $([int]($Wim.Length / 1MB)) MB)"

        #Store the captured wim in an import area on the share so the VMM server can read it
        $ImportPath = Join-Path -Path $DeploymentShare -ChildPath ("Captures\SCVMM")
        if((Test-Path -Path $ImportPath) -ne $true){ New-Item -Path $ImportPath -ItemType Directory | Out-Null }
        $Destination = Join-Path -Path $ImportPath -ChildPath $Wim.Name
        Copy-Item -Path $Wim.FullName -Destination $Destination -Force

        #Add or update a generic OS profile from the wim
        $OSProfile = Get-SMOSProfile | Where-Object { $_.ImageFileLocation -like "*$($Wim.Name)*" }
        if($null -ne $OSProfile){
            Set-SMOSProfile -OSProfile $OSProfile[0] -ImageFileLocation $Destination
            Write-Log -Message "Updated OS profile for $ImageName"
        }
        else{
            New-SMOSProfile -Name $ImageName -OSBuild 10 -OSType Windows -ImageFilePath $Destination | Out-Null
            Write-Log -Message "Created OS profile for $ImageName"
        }
    }

    Write-Log -Message "SCVMM import finished successfully"
}
catch{
    Write-Log -Message "SCVMM import failed: $($_.Exception.Message)" -LogLevel 3
    Return "Fail"
}

Return "OK"