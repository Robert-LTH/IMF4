<#
.Synopsis
    ImageFactory - MDT-free build validation.
.DESCRIPTION
    Takes the WIM images produced by IMF-Build, boots one Hyper-V VM per image
    against that capture (the WinPE engine re-applies it with DoCapture=no), and
    reports success/error from the per-VM status files the engine writes to
    <DeploymentShare>\Logs\<Serial>.status. Replaces the old flow of importing
    captures into MDT, creating Validate task sequences and polling MDT's REST
    monitor; no PSINI, MDTProvider or MicrosoftDeploymentToolkit module needed.
.NOTES
    Disclaimer: This script is provided 'AS IS' with no warranties, confers no rights and
    is not supported by the author.

.LINK
    http://www.deploymentbunny.com
#>
[cmdletbinding(SupportsShouldProcess=$True)]
Param(
    [parameter(mandatory=$false)] 
    [ValidateSet($True,$False)] 
    $KeepVMs = $False
)

#Set start time
$StartTime = Get-Date

#Initial Settings
$CurrentPath = split-path -parent $MyInvocation.MyCommand.Path
$RootPath = split-path -parent $CurrentPath
$Log = "$RootPath\IMF.log"
$Global:ScriptLogFilePath = "$RootPath\IMF.log"
$XMLFile = "$RootPath\IMF.xml"
$Global:writetoscreen = $true

#Importing modules
Import-Module IMFFunctions -ErrorAction Stop -WarningAction Stop -Force
Write-Log -Message "Module IMFFunctions imported"

#Read Settings from XML
Write-Log -Message "Reading $XMLFile"
[xml]$Settings = Get-Content $XMLFile -ErrorAction Stop -WarningAction Stop

#Verify Connection to DeploymentRoot
$DeployrootPath = $Settings.Settings.Deployment.DeploymentShare
If([string]::IsNullOrEmpty($DeployrootPath)){
    Write-Log -Message "No deployment share configured, run IMF-Configure.ps1 first";Return "Fail";Exit
}
Write-Log -Message "Verify path to $DeployrootPath"
$Result = Test-Path -Path $DeployrootPath
If($Result -ne $true){
    Write-Log -Message "Cannot access $DeployrootPath , will break"
    Return "Fail"
    Exit
}
$Root = $DeployrootPath

#Verify access to the PE boot image and upload it to the Hyper-V host
Write-Log -Message "Verify access to boot image"
$PEBootImage = [string]$Settings.Settings.Deployment.PEBootImage
if((Test-Path -Path $PEBootImage) -eq $true){
    Write-Log -Message "Access to $PEBootImage is ok"
    $DestinationFolder = "\\" + $($Settings.Settings.HyperV.Computername) + "\" + $($Settings.Settings.HyperV.ISOLocation -replace ":","$")
    Copy-Item -Path $PEBootImage -Destination $DestinationFolder -Force
}else{
    Write-Warning "Could not access $PEBootImage";BREAK
}

#Discover the WIM captures produced by IMF-Build and keep the matching manifest entries.
# A capture is named <ComputerName>.wim, so map back to its manifest id via ImageId.
Write-Log -Message "Discover built images in $Root\Captures"
$ManifestPath = "$Root\Config\ImportManifest.ini"
$RefImages = Read-ImfIniFile -Path $ManifestPath
if(-not $RefImages -or $RefImages.Count -eq 0){
    Write-Log -Message "Sorry, could not find any imported images in the manifest , run IMF-ImportISO.ps1 first"
    Return "Fail"
    Exit
}
$CaptureFolder = "$Root\Captures"
$CapturesToValidate = @()
foreach($wim in (Get-ChildItem -Path $CaptureFolder -Filter *.wim)){
    foreach($Ref in @($RefImages.Keys)){
        $info = $RefImages[$Ref]
        if($info.ImageName -and ($wim.BaseName -eq [string]$info.ImageName -or $wim.BaseName -eq ([string]$info.SourceOSFolder).Trim())){
            $CapturesToValidate += [pscustomobject]@{
                Id      = [string]$Ref
                WimPath = $wim.FullName
                Info    = $info
            }
        }
    }
}
if($CapturesToValidate.count -eq 0){
    Write-Log -Message "No matching captures found in $CaptureFolder, run IMF-Build.ps1 first"
    Return "Fail"
    Exit
}
Foreach($C in $CapturesToValidate){
    Write-Log -Message "$($C.Id) -> $($C.WimPath)"
}

#Verify Connection to Hyper-V host
Write-Log -Message "Verify Connection to Hyper-V host"
$HyperVHostName = $Settings.Settings.HyperV.Computername
$Result = Test-VIAHypervConnection -Computername $HyperVHostName -ISOFolder $Settings.Settings.HyperV.ISOLocation -VMFolder $Settings.Settings.HyperV.VMLocation -VMSwitchName $Settings.Settings.HyperV.SwitchName
If($Result -ne $true){
    Write-Log -Message "$HyperVHostName is not ready, will break"
    Return "Fail"
    Exit
}
elseIf($Result -eq $true){
    Write-Log -Message "$HyperVHostName is ready, moving on"
}

#Build VM's (one per capture), each booted from the share's PE image. Notes carries "VALIDATE".
Write-Log -Message "Building VM's"
$BIOSSerialNumbers = @{}
Foreach($C in $CapturesToValidate){
    #VM names must stay within Hyper-V's 21 char limit; config keys use the full id.
    $VMName = [string]$C.Id; if($VMName.Length -gt 21){ $VMName = ([string]$C.Id).Replace(' ','').Substring(0,21) }
    $VMMemory = [int]$($Settings.Settings.HyperV.StartUpRAM) * 1GB
    $VMPath = $($Settings.Settings.HyperV.VMLocation)
    $VMBootimage = "\\" + $($Settings.Settings.HyperV.Computername) + "\" + $($Settings.Settings.HyperV.ISOLocation -replace ":","$") + "\" + ($PEBootImage | Split-Path -Leaf)
    $VMVHDSize = [int]$($Settings.Settings.HyperV.VHDSize) * 1GB
    $VMVlanID = $($Settings.Settings.HyperV.VLANID)
    $VMVCPU = $($Settings.Settings.HyperV.NoCPU)
    $VMSwitch = $($Settings.Settings.HyperV.SwitchName)
    Write-Log -Message "Building $VMName"

    #The validation image is throwaway: no product key, no feature injection.
    #Product keys are still validated when the real builds run (see IMF-Build).
    if(([string]$C.Id).StartsWith('VWSB17623')){
        Write-Log -Message "$($C.Id) is VWSB17623"
    }

    $null = Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
    Param(
        $VMName,
        $VMMemory,
        $VMPath,
        $VMBootimage,
        $VMVHDSize,
        $VMVlanID,
        $VMVCPU,
        $VMSwitch
    )        
    #Check if VM exist
    if(!((Get-VM | Where-Object -Property Name -EQ -Value $VMName).count -eq 0)){
        Write-Warning -Message "VM exist"
        Return "Fail"
        Exit
    }

    #Create VM 
    $VM = New-VM -Name $VMName -MemoryStartupBytes $VMMemory -Path $VMPath -NoVHD -Generation 1
    Write-Verbose "$($VM.Name) is created"

    #Disable dynamic memory 
    Set-VMMemory -VM $VM -DynamicMemoryEnabled $false
    Write-Verbose "Dynamic memory is disabled on $($VM.Name)"

    #Connect to VMSwitch 
    Connect-VMNetworkAdapter -VMNetworkAdapter (Get-VMNetworkAdapter -VM $VM) -SwitchName $VMSwitch
    Write-Verbose "$($VM.Name) is connected to $VMSwitch"

    #Set vCPU
    if($VMVCPU -ne "1"){
        $Result = Set-VMProcessor -Count $VMVCPU -VM $VM -Passthru
        Write-Verbose "$($VM.Name) has $($Result.count) vCPU"
    }
    
    #Set VLAN
    If($VMVlanID -ne "0"){
        $Result = Set-VMNetworkAdapterVlan -VlanId $VMVlanID -Access -VM $VM -Passthru
        Write-Verbose "$($VM.Name) is configured for VLANid $($Result.NativeVlanId)"
    }

    #Create empty disk (the capture itself is attached as the DVD boot target image only;
    #the engine applies the WIM over the share, not to this local disk)
    $VHD = $VMName + ".vhdx"
    $result = New-VHD -Path "$VMPath\$VMName\Virtual Hard Disks\$VHD" -SizeBytes $VMVHDSize -Dynamic -ErrorAction Stop
    Write-Verbose "$($result.Path) is created for $($VM.Name)"

    #Add VHDx
    $result = Add-VMHardDiskDrive -VMName $VMName -Path "$VMPath\$VMName\Virtual Hard Disks\$VHD" -Passthru
    Write-Verbose "$($result.Path) is attached to $VMName"
    
    #Connect the PE boot image 
    $result = Set-VMDvdDrive -VMName $VMName -Path $VMBootimage -Passthru
    Write-Verbose "$($result.Path) is attached to $VMName"

    #Set Notes so the wait/cleanup loops can find these VMs again
    Set-VM -VMName $VMName -Notes "VALIDATE"

    } -ArgumentList $VMName,$VMMemory,$VMPath,$VMBootimage,$VMVHDSize,$VMVlanID,$VMVCPU,$VMSwitch

    #Get BIOS Serialnumber from the VM and write its validation config
    Write-Log -Message "Get BIOS Serialnumber for $($C.Id)"
    $BIOSSerialNumber = Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
        Param(
        $VMName
        )
        $VMObject = Get-WmiObject -Namespace root\virtualization\v2 -Class Msvm_ComputerSystem -Filter "ElementName = '$VMName'"
        $VMObject.GetRelated('Msvm_VirtualSystemSettingData').BIOSSerialNumber
    } -ArgumentList $VMName

    #Store serialnumber for the cleanup process and drop any stale status from a previous run.
    $BIOSSerialNumbers.Add([string]$C.Id,[string]$BIOSSerialNumber)
    foreach($Artifact in @("$Root\Logs\$($([string]$BIOSSerialNumber).Trim()).status","$Root\Logs\$($([string]$BIOSSerialNumber).Trim()).log")){
        if(Test-Path -Path $Artifact -PathType Leaf){ Remove-Item -Path $Artifact -Force -ErrorAction SilentlyContinue }
    }

    #Point the engine at this capture instead of a Distribution source. SourceOSFolder and
    #InstallImageFile point straight at the WIM so no file staging/copying is needed;
    #DoCapture=no means the VM applies, boots bcdboot, then shuts down (Completed).
    Write-Log -Message "Write validation config for $($C.Id) (serial $BIOSSerialNumber)"
    Write-ImfImageConfig -Path "$Root\Config\Images\$BIOSSerialNumber.ini" `
        -ComputerName $VMName `
        -ImageId $C.Id `
        -SourceOSFolder '' `
        -InstallImageFile $C.WimPath `
        -ImageIndex 1 `
        -DoCapture 'no' `
        -EnableWSUS 'no'
}

#Start the VM's on Host. One at a time, keeping no more than ConcurrentRunningVMs-1 running;
# each engine always ends with shutdown /s, so the running count naturally drains.
Write-Log -Message "Start VM's on Host"
Write-Log -Message "ConcurrentRunningVMs is set to: $($Settings.Settings.ConcurrentRunningVMs)"
Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
    Param(
        $ConcurrentRunningVMs
    )
    $VmList = @(Get-VM | Where-Object -Property Notes -Like -Value "VALIDATE*" | Sort-Object Name)
    Foreach($Vm in $VmList){
        While(((Get-VM | Where-Object -Property Notes -Like -Value "VALIDATE*" | Where-Object -Property State -EQ -Value Running).Count) -gt ($ConcurrentRunningVMs - 1)){
            Write-Output "$(Get-Date): Currently running VM's: $((Get-VM | Where-Object -Property Notes -Like -Value 'VALIDATE*' | Where-Object -Property State -EQ -Value Running).Name)"
            Start-Sleep -Seconds 30
        }
        $null = Start-VM -VM $Vm
        Write-Output "$(Get-Date): Started '$($Vm.Name)'"
        Start-Sleep -Seconds 30
    }
} -ArgumentList $([int]$Settings.Settings.ConcurrentRunningVMs)

#Wait until every validation has reached a terminal state (Completed/Error) in its
#status file; VM-off detection prevents a dead PE from hanging this.
Write-Log -Message "Wait until they are done"
Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
    Param(
    )
    Do{
        Foreach($ValVM in (Get-VM | Where-Object -Property Notes -Like -Value "VALIDATE*")){
            Write-Output "'$($ValVM.Name)' state: $($ValVM.State)"
        }
        Start-Sleep -Seconds 30
    }until((Get-VM | Where-Object -Property Notes -Like -Value "VALIDATE*" | Where-Object -Property State -EQ -Value Running).count -eq '0')
}

#Report per-capture results from the engine status files and remove their configs.
Write-Log -Message "Read validation results"
$LogsPath = "$Root\Logs"
foreach($C in $CapturesToValidate){
    $Serial = [string]$BIOSSerialNumbers[$C.Id]
    if(-not $Serial -or -not $Serial.Trim()){
        Write-Warning "No BIOS serial captured for $($C.Id); cannot read its status file"
        continue
    }
    #The engine writes its status file keyed by BIOS serial.
    $Status = Get-ImfVmStatus -LogsPath $LogsPath -Serial $Serial.Trim()
    if(-not $Status){
        Write-Warning "No status file for $($C.Id) (serial '$Serial'); the engine never started"
        continue
    }
    Write-Log -Message "$($C.Id) : $($Status.State) - $($Status.Message)"
}

#Remove the per-serial validation configs now that they were consumed
Write-Log -Message "Remove validation configs"
Foreach($Obj in $BIOSSerialNumbers.Values){
    $ConfigFile = "$Root\Config\Images\$($Obj.Trim()).ini"
    if(Test-Path -Path $ConfigFile){ Remove-Item -Path $ConfigFile -Force }
}

#Cleanup Reference VMs
if($KeepVMs -eq $false){
    Write-Log -Message "Cleanup Reference VMs"
    Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
        $ValVMs = Get-VM | Where-Object -Property Notes -Like -Value "VALIDATE*" 
        Foreach($ValVM in $ValVMs){
            $VM = Get-VM -VMName $ValVM.Name
            Write-Verbose "Deleting $($VM.Name) on $($VM.Computername) at $($VM.ConfigurationLocation)"
            Remove-VM -VM $VM -Force
            Remove-Item -Path $VM.ConfigurationLocation -Recurse -Force
        }
    }
}

#Final update
Write-Log -Message "Done"
Return "OK"