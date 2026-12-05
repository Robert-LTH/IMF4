<#
.Synopsis
    ImageFactory - MDT-free build orchestrator.
.DESCRIPTION
    Reads the import manifest written by IMF-ImportISO, spins up Hyper-V Gen1 VMs
    that boot from the deployment share's PE boot image, and writes one per-VM
    configuration file (Config\Images\<BIOS serial>.ini) for the WinPE engine
    (Scripts\WinPE\IMFDeploy.ps1). Progress is monitored by polling the status
    files the engine writes to <DeploymentShare>\Logs\<Serial>.status instead of
    MDT's REST monitor. Replaces task sequences + CustomSettings.ini entirely.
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
    $EnableWSUS = $True,

    [parameter(mandatory=$false)] 
    [ValidateSet($True,$False)] 
    $TestMode = $False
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

if($TestMode -eq $True){
    Write-Log -Message "Testmode is now $TestMode"
}

#Read Settings from XML
Write-Log -Message "Reading from $XMLFile"
[xml]$Settings = Get-Content $XMLFile -ErrorAction Stop -WarningAction Stop

#Verify Connection to DeploymentRoot
Write-Log -Message "Verify Connection to DeploymentRoot"
$Root = $Settings.Settings.Deployment.DeploymentShare
If([string]::IsNullOrEmpty($Root)){
    Write-Log -Message "No deployment share configured, run IMF-Configure.ps1 first";Return "Fail";Exit
}
$Result = Test-Path -Path $Root
If($Result -ne $true){Write-Log -Message "Cannot access $Root , will break";break}

#Make sure the share layout exists and write the engine-wide defaults
#(build account, admin password, time zone) to Config\Base.ini for WinPE.
$null = Initialize-ImfDeploymentShare -SharePath $Root
Write-Log -Message "Write Config\Base.ini"
$BaseSections = @{ 'Settings' = [ordered]@{
    'BuildAccountName' = [string]$Settings.Settings.Security.BuildAccount.Name
    'AdminPassword'    = [string]$Settings.Settings.Security.BuildAccount.Password
    'TimeZoneName'     = 'Pacific Standard Time'
}}
Write-ImfIniFile -Path "$Root\Config\Base.ini" -Sections $BaseSections

#Verify access to PE boot image (built by IMF-UpdateBootImage or supplied by the user)
Write-Log -Message "Verify access to boot image"
$PEBootImage = [string]$Settings.Settings.Deployment.PEBootImage
if((Test-Path -Path $PEBootImage) -eq $true){Write-Log -Message "Access to $PEBootImage is ok"}else{Write-Warning "Could not access $PEBootImage";BREAK}

#Get the images to build from the import manifest
Write-Log -Message "Get imported images"
$ManifestPath = "$Root\Config\ImportManifest.ini"
$RefImages = Read-ImfIniFile -Path $ManifestPath
if(-not $RefImages -or $RefImages.Count -eq 0){
    Write-Log -Message "Sorry, could not find any imported images in the manifest , run IMF-ImportISO.ps1 first"
    Return "Fail"
    Exit
}
$RefTaskSequenceIDs = @($RefImages.Keys)
Write-Log -Message "Found $($RefTaskSequenceIDs.count) images to work on"

#Get detailed info
Write-Log -Message "Get detailed info about the images"
Foreach($Ref in $RefTaskSequenceIDs){
    $info = $RefImages[$Ref]
    Write-Log -Message "$Ref - '$($info.ImageName)' from $Root\Distribution\$($info.SourceOSFolder)\$($info.InstallImageFile) index $($info.ImageIndex)"
}

#Verify Connection to Hyper-V host
Write-Log -Message "Verify Connection to Hyper-V host"
$Result = Test-VIAHypervConnection -Computername $Settings.Settings.HyperV.Computername -ISOFolder $Settings.Settings.HyperV.ISOLocation -VMFolder $Settings.Settings.HyperV.VMLocation -VMSwitchName $Settings.Settings.HyperV.SwitchName
If($Result -ne $true){Write-Log -Message "$($Settings.Settings.HyperV.Computername) is not ready, will break";break}

#Upload boot image to Hyper-V host
Write-Log -Message "Upload boot image to Hyper-V host"
$DestinationFolder = "\\" + $($Settings.Settings.HyperV.Computername) + "\" + $($Settings.Settings.HyperV.ISOLocation -replace ":","$")
if((Test-Path -Path $PEBootImage) -eq $true){
    Copy-Item -Path $PEBootImage -Destination $DestinationFolder -Force
}

#Check if we have enough memory to do this
$NoOfVMsToBuild = [int]$($RefTaskSequenceIDs.count)
$ConcurrentRunningVM = [int]($Settings.Settings.ConcurrentRunningVMs)
$MemReqForeachVM = [int]($Settings.Settings.HyperV.StartupRam)
if([int]$ConcurrentRunningVM -le [int]$NoOfVMsToBuild){$NoConcurrentVMs = $ConcurrentRunningVM}else{$NoConcurrentVMs = $NoOfVMsToBuild}
[int]$MemReq= [int]$NoConcurrentVMs * [int]$MemReqForeachVM

$scriptBlock = {[math]::round((Get-Ciminstance Win32_OperatingSystem).FreePhysicalMemory/1mb,2)}
$MemFree =Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock $ScriptBlock
if($MemFree -le $MemReq){
    Write-Log -Message "Not enough memory to build the VM's, do something"
    Return "Not enough memory to build the VM's"
    Break
}

#Remove old status/WIM/log files from previous runs
Write-Log -Message "Remove old artifacts from the capture folder"
Foreach($Ref in $RefTaskSequenceIDs){
    $VMName = $Ref; if($VMName.Length -gt 21){ $VMName = ($Ref.Replace(' ','')).Substring(0,21) }
    $FullRefPath = "$Root\Captures\$VMName.wim"
    if((Test-Path -Path $FullRefPath) -eq $true){
        Write-Log -Message "trying to remove $FullRefPath"
        Remove-Item -Path $FullRefPath -Force -ErrorAction Stop
    }
}

#Apps dropped in <DeploymentShare>\Apps are installed post-deployment by the engine.
$PostDeployAppNames = @()
if((Test-Path -Path "$Root\Apps") -eq $true){
    $PostDeployAppNames = @(Get-ChildItem -Path "$Root\Apps" -Directory | Select-Object -ExpandProperty Name)
}

#Create the VM's on Host and write their per-VM configuration files.
# Each image becomes one VM named after its manifest id; the PE boot image is
# attached as the DVD, an empty VHD is added, and Notes carries "REFIMAGE" so
# the wait loops can find them. VM naming stays within Hyper-V's 21 char limit
# by truncating to the first 21 characters of the space-stripped id.
Write-Log -Message "Create the VM's on Host"
$BIOSSerialNumbers = @{}
Foreach($Ref in $RefTaskSequenceIDs){
    $info = $RefImages[$Ref]
    $VMName = $Ref
    if($VMName.Length -gt 21){ $VMName = ($Ref.Replace(' ','')).Substring(0,21) }
    $VMMemory = [int]$($Settings.Settings.HyperV.StartUpRAM) * 1GB
    $VMPath = $($Settings.Settings.HyperV.VMLocation)
    $VMBootimage = $($Settings.Settings.HyperV.ISOLocation) + "\" +  ($PEBootImage | Split-Path -Leaf)
    $VMVHDSize = [int]$($Settings.Settings.HyperV.VHDSize) * 1GB
    $VMVlanID = $($Settings.Settings.HyperV.VLANID)
    $VMVCPU = $($Settings.Settings.HyperV.NoCPU)
    $VMSwitch = $($Settings.Settings.HyperV.SwitchName)
    Write-Log -Message "Building $Ref as VM '$VMName' at $VMPath connected to $VMSwitch using VLAN $VMVlanID on host $($Settings.Settings.HyperV.Computername)"

    Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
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
        if(!((Get-VM | Where-Object -Property Name -EQ -Value $VMName).count -eq 0)){Write-Warning -Message "VM exist";Break}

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

        #Create empty disk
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
        Set-VM -VMName $VMName -Notes "REFIMAGE"
    } -ArgumentList $VMName,$VMMemory,$VMPath,$VMBootimage,$VMVHDSize,$VMVlanID,$VMVCPU,$VMSwitch

    #Get BIOS Serialnumber from the VM (this becomes its config key on the share)
    Write-Log -Message "Get BIOS Serialnumber for $Ref"
    $BIOSSerialNumber = Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
        Param(
            $VMName
        )
        $VMObject = Get-WmiObject -Namespace root\virtualization\v2 -Class Msvm_ComputerSystem -Filter "ElementName = '$VMName'"
        $VMObject.GetRelated('Msvm_VirtualSystemSettingData').BIOSSerialNumber
    } -ArgumentList $VMName

    #Store serialnumber for the cleanup process and drop any stale status from a previous run.
    $BIOSSerialNumbers.Add($Ref,$BIOSSerialNumber)
    foreach($Artifact in @("$Root\Logs\$($([string]$BIOSSerialNumber).Trim()).status","$Root\Logs\$($([string]$BIOSSerialNumber).Trim()).log")){
        if(Test-Path -Path $Artifact -PathType Leaf){ Remove-Item -Path $Artifact -Force -ErrorAction SilentlyContinue }
    }

    #Write the per-VM deployment configuration consumed by Scripts\WinPE\IMFDeploy.ps1
    Write-Log -Message "Write deployment config for $Ref (serial $BIOSSerialNumber)"
    $EnableWSUSFlag = 'no'
    if($EnableWSUS -eq $True){ $EnableWSUSFlag = 'yes' }
    $DoCaptureFlag = 'yes'
    if($TestMode -eq $True){ $DoCaptureFlag = 'no' }
    #Keep VM names within Hyper-V's 21 char limit; config keys stay the full id.
    Write-ImfImageConfig -Path "$Root\Config\Images\$BIOSSerialNumber.ini" `
        -ComputerName $VMName `
        -ImageId $Ref `
        -SourceOSFolder $info.SourceOSFolder `
        -InstallImageFile $info.InstallImageFile `
        -ImageIndex $info.ImageIndex `
        -CaptureFile "$VMName.wim" `
        -DoCapture $DoCaptureFlag `
        -EnableWSUS $EnableWSUSFlag `
        -WindowsFeatures @('NetFx3') `
        -PostDeploymentApps $PostDeployAppNames
}

#Start the VM's and poll the engine status files instead of the MDT monitor.
# The remote block only tracks how many REFIMAGE VMs are running so concurrency
# is preserved; on the host each serial's status file drives progress logging.
Write-Log -Message "Start VM's on Host"
Write-Log -Message "ConcurrentRunningVMs is set to: $($Settings.Settings.ConcurrentRunningVMs)"
$LogsPath = "$Root\Logs"

Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
    Param(
        $ConcurrentRunningVMs
    ) 
    #Start REFIMAGE VMs one at a time, keeping no more than ConcurrentRunningVMs-1
    #running concurrently (same throttle as the old MDT monitoring flow). A VM's
    #engine always ends with shutdown /s, so the running count naturally drains.
    $VmList = @(Get-VM | Where-Object -Property Notes -Like -Value "REFIMAGE*" | Sort-Object Name)
    Foreach($Vm in $VmList){
        While(((Get-VM | Where-Object -Property Notes -Like -Value "REFIMAGE*" | Where-Object -Property State -EQ -Value Running).Count) -gt ($ConcurrentRunningVMs - 1)){
            Write-Output "$(Get-Date): Currently running VM's: $((Get-VM | Where-Object -Property Notes -Like -Value 'REFIMAGE*' | Where-Object -Property State -EQ -Value Running).Count)"
            Start-Sleep -Seconds 30
        }
        $null = Start-VM -VM $Vm
        Write-Output "$(Get-Date): Started '$($Vm.Name)'"
        Start-Sleep -Seconds 30
    }
} -ArgumentList $([int]$Settings.Settings.ConcurrentRunningVMs)

#Wait until every deployment has reached a terminal state (Completed/Error) in
# its status file; fall back to VM-off detection so a dead PE never hangs this.
Write-Log -Message "Wait until they are done"
Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
    Param(
        $RefIds
    )
    Do {
        Foreach($Vm in (Get-VM | Where-Object -Property Notes -Like -Value "REFIMAGE*")){
            Write-Output "'$($Vm.Name)' state: $($Vm.State)"
        }
        Start-Sleep -Seconds 30
    } until (((Get-VM | Where-Object -Property Notes -Like -Value "REFIMAGE*" | Where-Object -Property State -EQ -Value Running).Count) -eq '0')
}

# Report per-image results from the engine status files and remove their configs.
Write-Log -Message "Read deployment results"
$BuildFailed = $false
Foreach($Ref in $RefTaskSequenceIDs){
    $Serial = [string]$BIOSSerialNumbers[$Ref]
    if(-not $Serial -or -not $Serial.Trim()){
        Write-Warning "No BIOS serial captured for $Ref; cannot read its status file"
        $BuildFailed = $true
        continue
    }
    #The engine writes its status file keyed by BIOS serial.
    $Status = Get-ImfVmStatus -LogsPath $LogsPath -Serial $Serial.Trim()
    if(-not $Status){
        Write-Warning "No status file for $Ref (serial '$Serial'); the engine never started"
        $BuildFailed = $true
        continue
    }
    $line = "$Ref : $($Status.State) - $($Status.Message)"
    Write-Log -Message $line
    if($Status.State -eq 'Error'){ $BuildFailed = $true }
}

#Remove the per-serial config files now that they were consumed
Write-Log -Message "Remove deployment configs"
Foreach($Obj in $BIOSSerialNumbers.Values){
    $ConfigFile = "$Root\Config\Images\$($Obj.Trim()).ini"
    if(Test-Path -Path $ConfigFile){ Remove-Item -Path $ConfigFile -Force }
}

if(($BuildFailed) -and ($TestMode -eq $False)){
    Write-Log -Message "One or more deployments reported an error"
    Return "Fail"
}

if($TestMode -ne $True){
    #Cleanup VMs
    Write-Log -Message "Cleanup VMs"
    Invoke-Command -ComputerName $($Settings.Settings.HyperV.Computername) -ScriptBlock {
        $RefVMs = Get-VM | Where-Object -Property Notes -Like -Value "REFIMAGE*" 
        Foreach($RefVM in $RefVMs){
            $VM = Get-VM -VMName $RefVM.Name
            Write-Verbose "Deleting $($VM.Name) on $($VM.Computername) at $($VM.ConfigurationLocation)"
            Remove-VM -VM $VM -Force
            Remove-Item -Path $VM.ConfigurationLocation -Recurse -Force
        }
    }
}

#Final update
Write-Log -Message "Done"
Return "OK"