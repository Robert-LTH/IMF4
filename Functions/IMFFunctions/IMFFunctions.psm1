Function Update-Log
{
    Param(
    [Parameter(
        Mandatory=$true, 
        ValueFromPipeline=$true,
        ValueFromPipelineByPropertyName=$true,
        Position=0
    )]
    [string]$Data,

    [Parameter(
        Mandatory=$false, 
        ValueFromPipeline=$true,
        ValueFromPipelineByPropertyName=$true,
        Position=0
    )]
    [string]$Solution = $Solution,

    [Parameter(
        Mandatory=$false, 
        ValueFromPipeline=$true,
        ValueFromPipelineByPropertyName=$true,
        Position=1
    )]
    [validateset('Information','Warning','Error')]
    [string]$Class = "Information"

    )
    $global:ScriptLogFilePath = $Log
    $LogString = "$Solution, $Data, $Class, $(Get-Date)"
    $HostString = "$Solution, $Data, $(Get-Date)"

    
    Add-Content -Path $Log -Value $LogString
    switch ($Class)
    {
        'Information'{
            Write-Host $HostString -ForegroundColor Gray
            }
        'Warning'{
            Write-Host $HostString -ForegroundColor Yellow
            }
        'Error'{
            Write-Host $HostString -ForegroundColor Red
            }
        Default {}
    }
}
Function Test-VIAHypervConnection
{
    Param(
        $Computername,
        $ISOFolder,
        $VMFolder,
        $VMSwitchName
    )
    #Verify SMB access
    $Result = Test-NetConnection -ComputerName $Computername -CommonTCPPort SMB
    If ($Result.TcpTestSucceeded -eq $true){Write-Verbose "SMB Connection to $Computername is ok"}else{Write-Warning "SMB Connection to $Computername is NOT ok";Return $False}

    #Verify WinRM access
    $Result = Test-NetConnection -ComputerName $Computername -CommonTCPPort WINRM
    If ($Result.TcpTestSucceeded -eq $true){Write-Verbose "WINRM Connection to $Computername is ok"}else{Write-Warning "WINRM Connection to $Computername is NOT ok";Return $False}

    #Verify that Microsoft-Hyper-V-Management-PowerShell is installed
    Invoke-Command -ComputerName $Computername -ScriptBlock {
        $Result = (Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell)
        Write-Verbose "$($Result.DisplayName) is $($Result.State)"
        If($($Result.State) -ne "Enabled"){Write-Warning "$($Result.DisplayName) is not Enabled";Return $False}
    }

    #Verify that Microsoft-Hyper-V-Management-PowerShell is installed
    Invoke-Command -ComputerName $Computername -ScriptBlock {
        $Result = (Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V)
        If($($Result.State) -ne "Enabled"){Write-Warning "$($Result.DisplayName) is not Enabled";Return $False}
    }

    #Verify that Hyper-V is running
    Invoke-Command -ComputerName $Computername -ScriptBlock {
        $Result = (Get-Service -Name vmms)
        Write-Verbose "$($Result.DisplayName) is $($Result.Status)"
        If($($Result.Status) -ne "Running"){Write-Warning "$($Result.DisplayName) is not Running";Return $False}
    }

    #Verify that the ISO Folder is created
    Invoke-Command -ComputerName $Computername -ScriptBlock {
        Param(
        $ISOFolder
        )
        $result = New-Item -Path $ISOFolder -ItemType Directory -Force
    } -ArgumentList $ISOFolder

    #Verify that the VM Folder is created
    Invoke-Command -ComputerName $Computername -ScriptBlock {
        Param(
        $VMFolder
        )
        $result = New-Item -Path $VMFolder -ItemType Directory -Force
    } -ArgumentList $VMFolder

    #Verify that the VMSwitch exists
    Invoke-Command -ComputerName $Computername -ScriptBlock {
        Param(
        $VMSwitchName
        )
        if(((Get-VMSwitch | Where-Object -Property Name -EQ -Value $VMSwitchName).count) -eq "1"){Write-Verbose "Found $VMSwitchName"}else{Write-Warning "No switch with the name $VMSwitchName found";Return $False}
    } -ArgumentList $VMSwitchName
    Return $True
}
Function Start-Log
{
[CmdletBinding()]
    param (
    [ValidateScript({ Split-Path $_ -Parent | Test-Path })]
	[string]$FilePath
    )
	
    try
    {
        if (!(Test-Path $FilePath))
	{
	    ## Create the log file
	    New-Item $FilePath -Type File | Out-Null
	}
		
	## Set the global variable to be used as the FilePath for all subsequent Write-Log
	## calls in this session
	$global:ScriptLogFilePath = $FilePath
    }
    catch
    {
        Write-Error $_.Exception.Message
    }
}
Function Write-Log
{
param (
    [Parameter(Mandatory = $true)]
    [string]$Message,
		
    [Parameter()]
    [ValidateSet(1, 2, 3)]
    [string]$LogLevel = 1
   )

    $TimeGenerated = "$(Get-Date -Format HH:mm:ss).$((Get-Date).Millisecond)+000"
    $Line = '<![LOG[{0}]LOG]!><time="{1}" date="{2}" component="{3}" context="" type="{4}" thread="" file="">'
    $LineFormat = $Message, $TimeGenerated, (Get-Date -Format MM-dd-yyyy), "$($MyInvocation.ScriptName | Split-Path -Leaf):$($MyInvocation.ScriptLineNumber)", $LogLevel
    #$LineFormat = $Message, $TimeGenerated, (Get-Date -Format MM-dd-yyyy), "$($MyInvocation.ScriptName | Split-Path -Leaf)", $LogLevel
    $Line = $Line -f $LineFormat
    Add-Content -Value $Line -Path $ScriptLogFilePath

    if($writetoscreen -eq $true){
        switch ($LogLevel)
        {
            '1'{
                Write-Host $Message -ForegroundColor Gray
                }
            '2'{
                Write-Host $Message -ForegroundColor Yellow
                }
            '3'{
                Write-Host $Message -ForegroundColor Red
                }
            Default {}
        }
    }

    if($writetolistbox -eq $true){
        $result1.Items.Add("$Message")
    }
}
Function Read-ImfIniFile
{
    <#
    .SYNOPSIS
    Parses a classic INI file (MDT-free replacement for PSINI/CustomSettings.ini).
    Returns a hashtable of section name -> ordered hashtable of key/value pairs.
    #>
    Param(
        [Parameter(Mandatory=$true)]
        [string]$Path
    )

    $Result = @{}
    if (!(Test-Path $Path)) { return $null }

    $CurrentSection = 'DEFAULT'
    If ($Result.ContainsKey($CurrentSection)) { $null = $Result.Remove($CurrentSection) }
    $Result[$CurrentSection] = @{}

    Foreach ($Line in (Get-Content -LiteralPath $Path))
    {
        $Line = $Line.Trim()
        If ($Line.Length -eq 0) { Continue }
        If ($Line.StartsWith(';') -or $Line.StartsWith('[#')) { Continue }

        If ($Line -match '^\[(.+)\]$')
        {
            $CurrentSection = $Matches[1].Trim()
            If (-not $Result.ContainsKey($CurrentSection)) { $Result[$CurrentSection] = @{} }
            Continue
        }

        If ($Line -match '^([^=]+)=(.*)$')
        {
            $Key = $Matches[1].Trim()
            $Value = $Matches[2].Trim()
            If (-not $Result.ContainsKey($CurrentSection)) { $Result[$CurrentSection] = @{} }
            $Result[$CurrentSection][$Key] = $Value
        }
    }

    return $Result
}

Function Write-ImfIniFile
{
    <#
    .SYNOPSIS
    Writes a classic INI file. Sections is an ordered hashtable: section name -> (ordered key/value hashtable).
    #>
    Param(
        [Parameter(Mandatory=$true)]
        [string]$Path,

        [Parameter(Mandatory=$true)]
        $Sections,

        [string]$Comment = ''
    )

    $Lines = @()
    If ($Comment) { Foreach ($C in $Comment) { $Lines += ";$C" } }

    Foreach ($SectionName in $Sections.Keys)
    {
        $Lines += ''
        $Lines += "[$SectionName]"
        Foreach ($Key in $Sections[$SectionName].Keys)
        {
            $Lines += "$Key=$($Sections[$SectionName][$Key])"
        }
    }

    Set-Content -LiteralPath $Path -Value $Lines -Encoding Unicode
}

Function Write-ImfImageConfig
{
    <#
    .SYNOPSIS
    Writes a per-VM deployment configuration INI (Config\Images\<Key>.ini) consumed by the WinPE engine.
    Replaces the per-serial CustomSettings.ini sections generated for MDT task sequences.
    #>
    Param(
        [Parameter(Mandatory=$true)]
        [string]$Path,

        [Parameter(Mandatory=$true)]
        [string]$ComputerName,

        [Parameter(Mandatory=$true)]
        [string]$ImageId,

        [Parameter(Mandatory=$true)]
        [string]$SourceOSFolder,

        [Parameter(Mandatory=$true)]
        [string]$InstallImageFile,

        [int]$ImageIndex = 1,

        [string]$CaptureFile,

        [ValidateSet('yes','no')]
        [string]$DoCapture = 'yes',

        [ValidateSet('yes','no')]
        [string]$EnableWSUS = 'no',

        [string[]]$WindowsFeatures = @(),

        [string[]]$PostDeploymentApps = @(),

        [string]$ProductKey = ''
    )

    $ImageSection = [ordered]@{
        ComputerName       = $ComputerName
        ImageId            = $ImageId
        SourceOSFolder     = $SourceOSFolder
        InstallImageFile   = $InstallImageFile
        ImageIndex         = $ImageIndex.ToString()
        CaptureFile        = $CaptureFile
        DoCapture          = $DoCapture
        EnableWSUS         = $EnableWSUS
        WindowsFeatures    = ($WindowsFeatures -join ';')
        PostDeploymentApps = ($PostDeploymentApps -join ';')
        ProductKey         = $ProductKey
    }

    Write-ImfIniFile -Path $Path -Sections @{ 'Image' = $ImageSection } -Comment @(
        'Per-image deployment configuration written by IMF-Build for the WinPE engine.'
    )
}

Function Initialize-ImfDeploymentShare
{
    <#
    .SYNOPSIS
    Creates the MDT-free deployment share folder tree and SMB share on the host.
    Replaces the MDT Deployment Share structure (Diagnostics, Control, Scripts, ...).
    #>
    Param(
        [Parameter(Mandatory=$true)]
        [string]$SharePath
    )

    $Folders = @('', 'Config', 'Config\Images', 'Distribution', 'Captures', 'Logs', 'Reports', 'Apps', 'boot')
    Foreach ($Folder in $Folders)
    {
        $Target = Join-Path -Path $SharePath -ChildPath $Folder
        If (-not (Test-Path -LiteralPath $Target)) { $null = New-Item -Path $Target -ItemType Directory }
    }

    # Ensure the share exists and is reachable anonymously so WinPE VMs can mount it.
    $ShareName = (Split-Path -Path $SharePath -Leaf) + '$'
    $Existing = Get-SmbShare | Where-Object { $_.Name -eq $ShareName }
    If ($Existing)
    {
        Set-SmbShareAccess -Name $ShareName -AccountName 'Everyone' -AccessRight Full -Force | Out-Null
    }
    Else
    {
        New-SmbShare -Name $ShareName -Path $SharePath -FullAccess 'Everyone' | Out-Null
    }

    return (Join-Path -Path '\\' -ChildPath "$($env:COMPUTERNAME)\$ShareName\")
}

Function Get-ImfVmStatus
{
    <#
    .SYNOPSIS
    Reads the per-VM status file written by the WinPE engine to <DeploymentShare>\Logs\<Serial>.status.
    Replaces MDT's Get-MDTOData REST polling. Returns $null when no valid status exists yet.
    #>
    Param(
        [Parameter(Mandatory=$true)]
        [string]$LogsPath,

        [Parameter(Mandatory=$true)]
        [string]$Serial
    )

    $StatusFile = Join-Path -Path $LogsPath -ChildPath "$Serial.status"
    If (-not (Test-Path -LiteralPath $StatusFile)) { return $null }

    $Parsed = Read-ImfIniFile -Path $StatusFile
    If (-not $Parsed.ContainsKey('Status') -or -not $Parsed['Status'].ContainsKey('State')) { return $null }

    return [pscustomobject]@{
        Serial   = $Serial
        State    = $Parsed['Status']['State']
        ImageId  = if ($Parsed['Status'].ContainsKey('ImageId')) { $Parsed['Status']['ImageId'] } else { '' }
        Percent  = if ($Parsed['Status'].ContainsKey('Percent'))  { $Parsed['Status']['Percent'] }  else { '' }
        Message  = if ($Parsed['Status'].ContainsKey('Message'))  { $Parsed['Status']['Message'] }  else { '' }
        Updated  = if ($Parsed['Status'].ContainsKey('Updated'))  { $Parsed['Status']['Updated'] }  else { '' }
    }
}

