function Get-MHQSystemOverview {
    <#
        .SYNOPSIS
            Describes Windows, the hardware, storage and firmware of this PC
    #>
    $os = Get-CimInstance Win32_OperatingSystem
    $computer = Get-CimInstance Win32_ComputerSystem
    $bios = Get-CimInstance Win32_BIOS
    $board = Get-CimInstance Win32_BaseBoard
    $versionKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
    $release = Get-MHQRegistryValue -Path $versionKey -Name "DisplayVersion" -Default "unknown"
    $revision = Get-MHQRegistryValue -Path $versionKey -Name "UBR" -Default 0
    $uptime = (Get-Date) - $os.LastBootUpTime

    "Windows      {0} {1} (build {2}.{3})" -f $os.Caption, $release, $os.BuildNumber, $revision
    "Installed    {0:yyyy-MM-dd}, running for {1}d {2}h {3}m" -f $os.InstallDate, $uptime.Days, $uptime.Hours, $uptime.Minutes
    "PC           {0} {1}" -f $computer.Manufacturer, $computer.Model
    "Board        {0} {1}" -f $board.Manufacturer, $board.Product
    "BIOS         {0} ({1:yyyy-MM-dd})" -f $bios.SMBIOSBIOSVersion, $bios.ReleaseDate

    foreach ($cpu in @(Get-CimInstance Win32_Processor)) {
        "CPU          {0} ({1} cores, {2} threads)" -f $cpu.Name.Trim(), $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors
    }

    $modules = @(Get-CimInstance Win32_PhysicalMemory)
    $speeds = @($modules.ConfiguredClockSpeed | Where-Object { $_ } | Select-Object -Unique) -join "/"
    $speedText = if ($speeds) { " at $speeds MT/s" } else { "" }
    "Memory       {0:N0} GB in {1} module(s){2}" -f ($computer.TotalPhysicalMemory / 1GB), $modules.Count, $speedText

    foreach ($gpu in @(Get-CimInstance Win32_VideoController)) {
        "Graphics     {0} (driver {1})" -f $gpu.Name, $gpu.DriverVersion
    }

    foreach ($disk in @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Sort-Object DeviceId)) {
        "Disk {0}       {1}, {2} {3}, {4:N0} GB" -f $disk.DeviceId, $disk.FriendlyName, $disk.BusType, $disk.MediaType, ($disk.Size / 1GB)
    }

    foreach ($volume in @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | Where-Object { $_.Size -gt 0 })) {
        "Drive {0}     {1:N0} GB free of {2:N0} GB" -f $volume.DeviceID, ($volume.FreeSpace / 1GB), ($volume.Size / 1GB)
    }
}

function Get-MHQPendingRestart {
    <#
        .SYNOPSIS
            Lists the reasons Windows is waiting for a restart
    #>
    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
        "Windows components"
    }
    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") {
        "Windows Update"
    }
}

function Get-MHQHealthChecks {
    <#
        .SYNOPSIS
            Checks the condition of this PC without changing anything
    #>
    foreach ($volume in @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | Where-Object { $_.Size -gt 0 })) {
        $percentFree = [math]::Round(($volume.FreeSpace / $volume.Size) * 100)
        $status = if ($percentFree -lt 8) { "BAD" } elseif ($percentFree -lt 15) { "WARN" } else { "OK" }
        New-MHQCheck -Status $status -Name "Free space $($volume.DeviceID)" -Detail ("{0}% free ({1:N0} GB)" -f $percentFree, ($volume.FreeSpace / 1GB))
    }

    foreach ($disk in @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Sort-Object DeviceId)) {
        $status = switch ("$($disk.HealthStatus)") { "Healthy" { "OK" } "Warning" { "WARN" } "Unhealthy" { "BAD" } default { "INFO" } }
        $detail = "$($disk.FriendlyName): $($disk.HealthStatus)"

        # Needs administrator rights, and many USB drives do not report it
        $counters = $disk | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
        if ($counters.Temperature -gt 0) { $detail += ", $($counters.Temperature) C" }
        if ($null -ne $counters.Wear -and "$($disk.MediaType)" -eq "SSD") {
            $detail += ", $($counters.Wear)% worn"
            if ($counters.Wear -ge 90) { $status = "BAD" } elseif ($counters.Wear -ge 80 -and $status -eq "OK") { $status = "WARN" }
        }
        New-MHQCheck -Status $status -Name "Disk $($disk.DeviceId)" -Detail $detail
    }

    $os = Get-CimInstance Win32_OperatingSystem
    $memoryUsed = [math]::Round((1 - ($os.FreePhysicalMemory / $os.TotalVisibleMemorySize)) * 100)
    New-MHQCheck -Status $(if ($memoryUsed -ge 90) { "WARN" } else { "OK" }) -Name "Memory in use" -Detail "$memoryUsed%"

    $uptimeDays = [math]::Floor(((Get-Date) - $os.LastBootUpTime).TotalDays)
    New-MHQCheck -Status $(if ($uptimeDays -ge 14) { "WARN" } else { "OK" }) -Name "Time since restart" -Detail "$uptimeDays day(s)"

    $pending = @(Get-MHQPendingRestart)
    if ($pending.Count -gt 0) {
        New-MHQCheck -Status "WARN" -Name "Pending restart" -Detail "Needed by $($pending -join ' and ')"
    } else {
        New-MHQCheck -Status "OK" -Name "Pending restart" -Detail "None"
    }

    # 22 is a device the user turned off and 45 one that is unplugged, neither is a fault
    $deviceErrors = @(Get-CimInstance Win32_PnPEntity -Filter "ConfigManagerErrorCode <> 0" |
        Where-Object { $_.ConfigManagerErrorCode -notin 22, 45 })
    if ($deviceErrors.Count -gt 0) {
        $names = @($deviceErrors | ForEach-Object { if ($_.Name) { $_.Name } else { $_.DeviceID } }) -join "; "
        New-MHQCheck -Status "WARN" -Name "Devices with problems" -Detail "$($deviceErrors.Count): $names"
    } else {
        New-MHQCheck -Status "OK" -Name "Devices with problems" -Detail "None"
    }

    $since = (Get-Date).AddDays(-30)
    $blueScreens = @(Get-WinEvent -FilterHashtable @{ LogName = "System"; ProviderName = "Microsoft-Windows-WER-SystemErrorReporting"; Id = 1001; StartTime = $since } -ErrorAction SilentlyContinue).Count
    New-MHQCheck -Status $(if ($blueScreens -ge 3) { "BAD" } elseif ($blueScreens) { "WARN" } else { "OK" }) -Name "Blue screens (30 days)" -Detail "$blueScreens"

    $powerLosses = @(Get-WinEvent -FilterHashtable @{ LogName = "System"; ProviderName = "Microsoft-Windows-Kernel-Power"; Id = 41; StartTime = $since } -ErrorAction SilentlyContinue).Count
    New-MHQCheck -Status $(if ($powerLosses) { "WARN" } else { "OK" }) -Name "Unclean power-offs (30d)" -Detail "$powerLosses"

    $lastUpdate = Get-HotFix -ErrorAction SilentlyContinue | Where-Object { $_.InstalledOn } | Sort-Object InstalledOn | Select-Object -Last 1
    if ($lastUpdate) {
        $updateAge = [math]::Floor(((Get-Date) - $lastUpdate.InstalledOn).TotalDays)
        New-MHQCheck -Status $(if ($updateAge -gt 60) { "WARN" } else { "OK" }) -Name "Last Windows update" -Detail "$updateAge day(s) ago ($($lastUpdate.HotFixID))"
    } else {
        New-MHQCheck -Status "INFO" -Name "Last Windows update" -Detail "Windows did not report one"
    }

    $fullCharge = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction SilentlyContinue)[0].FullChargedCapacity
    $designCharge = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction SilentlyContinue)[0].DesignedCapacity
    if ($fullCharge -and $designCharge) {
        $capacity = [math]::Min(100, [math]::Round(($fullCharge / $designCharge) * 100))
        New-MHQCheck -Status $(if ($capacity -lt 60) { "WARN" } else { "OK" }) -Name "Battery capacity" -Detail "$capacity% of its original capacity"
    }
}

function Get-MHQSecurityChecks {
    <#
        .SYNOPSIS
            Checks the security settings of this PC without changing anything
    #>
    $defender = Get-MpComputerStatus -ErrorAction SilentlyContinue
    $otherAntivirus = @(Get-CimInstance -Namespace root\SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction SilentlyContinue |
        Where-Object { $_.displayName -notlike "*Defender*" })
    if ($defender.RealTimeProtectionEnabled) {
        New-MHQCheck -Status "OK" -Name "Antivirus" -Detail "Microsoft Defender real-time protection is on"
        $age = [int]$defender.AntivirusSignatureAge
        New-MHQCheck -Status $(if ($age -gt 7) { "BAD" } elseif ($age -gt 2) { "WARN" } else { "OK" }) -Name "Antivirus definitions" -Detail "$age day(s) old"
        if ($null -ne $defender.IsTamperProtected) {
            New-MHQCheck -Status $(if ($defender.IsTamperProtected) { "OK" } else { "WARN" }) -Name "Tamper protection" -Detail $(if ($defender.IsTamperProtected) { "On" } else { "Off" })
        }
    } elseif ($otherAntivirus.Count -gt 0) {
        New-MHQCheck -Status "INFO" -Name "Antivirus" -Detail "Managed by $(@($otherAntivirus.displayName) -join ', '). Check its status in that app."
    } else {
        New-MHQCheck -Status "BAD" -Name "Antivirus" -Detail "No active antivirus was found"
    }

    $profilesOff = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -ne "True" })
    if ($profilesOff.Count -gt 0) {
        New-MHQCheck -Status "BAD" -Name "Firewall" -Detail "Off for: $(@($profilesOff.Name) -join ', ')"
    } else {
        New-MHQCheck -Status "OK" -Name "Firewall" -Detail "On for all networks"
    }

    $uac = Get-MHQRegistryValue -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" -Name "EnableLUA" -Default 1
    New-MHQCheck -Status $(if ($uac -eq 1) { "OK" } else { "BAD" }) -Name "User Account Control" -Detail $(if ($uac -eq 1) { "On" } else { "Off" })

    $secureBoot = Get-MHQRegistryValue -Path "HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State" -Name "UEFISecureBootEnabled"
    if ($null -eq $secureBoot) {
        New-MHQCheck -Status "WARN" -Name "Secure Boot" -Detail "Not supported, or Windows starts in legacy BIOS mode"
    } else {
        New-MHQCheck -Status $(if ($secureBoot -eq 1) { "OK" } else { "WARN" }) -Name "Secure Boot" -Detail $(if ($secureBoot -eq 1) { "On" } else { "Off" })
    }

    $tpm = Get-CimInstance -Namespace root\cimv2\Security\MicrosoftTpm -ClassName Win32_Tpm -ErrorAction SilentlyContinue
    if ($tpm) {
        New-MHQCheck -Status "OK" -Name "TPM" -Detail "Present, version $(@("$($tpm.SpecVersion)" -split ',')[0])"
    } elseif (Get-CimInstance Win32_PnPEntity -Filter "PNPClass='SecurityDevices'" -ErrorAction SilentlyContinue) {
        New-MHQCheck -Status "OK" -Name "TPM" -Detail "Present"
    } else {
        New-MHQCheck -Status "WARN" -Name "TPM" -Detail "Not found"
    }

    $bitLocker = Get-CimInstance -Namespace root\cimv2\Security\MicrosoftVolumeEncryption -ClassName Win32_EncryptableVolume -Filter "DriveLetter='$env:SystemDrive'" -ErrorAction SilentlyContinue
    if ($bitLocker) {
        New-MHQCheck -Status $(if ($bitLocker.ProtectionStatus -eq 1) { "OK" } else { "WARN" }) -Name "Drive encryption" -Detail $(if ($bitLocker.ProtectionStatus -eq 1) { "BitLocker is on for $env:SystemDrive" } else { "$env:SystemDrive is not protected by BitLocker" })
    } else {
        New-MHQCheck -Status "INFO" -Name "Drive encryption" -Detail "BitLocker status is not available"
    }

    $lsa = Get-MHQRegistryValue -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa" -Name "RunAsPPL" -Default 0
    New-MHQCheck -Status $(if ($lsa -in 1, 2) { "OK" } else { "WARN" }) -Name "LSA protection" -Detail $(if ($lsa -in 1, 2) { "On" } else { "Not set. See Tweaks > Security Hardening" })

    $smb1 = (Get-SmbServerConfiguration -ErrorAction SilentlyContinue).EnableSMB1Protocol
    if ($null -eq $smb1) {
        New-MHQCheck -Status "INFO" -Name "SMBv1 server" -Detail "Status is not available"
    } else {
        New-MHQCheck -Status $(if ($smb1) { "BAD" } else { "OK" }) -Name "SMBv1 server" -Detail $(if ($smb1) { "On. See Tweaks > Security Hardening" } else { "Off" })
    }

    $llmnr = Get-MHQRegistryValue -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient" -Name "EnableMulticast" -Default 1
    New-MHQCheck -Status $(if ($llmnr -eq 0) { "OK" } else { "WARN" }) -Name "LLMNR" -Detail $(if ($llmnr -eq 0) { "Off" } else { "On. See Tweaks > Security Hardening" })

    $terminalServer = "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server"
    if ((Get-MHQRegistryValue -Path $terminalServer -Name "fDenyTSConnections" -Default 1) -eq 0) {
        $networkLevel = Get-MHQRegistryValue -Path "$terminalServer\WinStations\RDP-Tcp" -Name "UserAuthentication" -Default 0
        New-MHQCheck -Status $(if ($networkLevel -eq 1) { "WARN" } else { "BAD" }) -Name "Remote Desktop" -Detail $(if ($networkLevel -eq 1) { "On, with Network Level Authentication" } else { "On, without Network Level Authentication" })
    } else {
        New-MHQCheck -Status "OK" -Name "Remote Desktop" -Detail "Off"
    }

    $guest = Get-CimInstance Win32_UserAccount -Filter "LocalAccount=True" -ErrorAction SilentlyContinue | Where-Object { $_.SID -like "*-501" }
    if ($guest) {
        New-MHQCheck -Status $(if ($guest.Disabled) { "OK" } else { "WARN" }) -Name "Guest account" -Detail $(if ($guest.Disabled) { "Off" } else { "On" })
    }

    # Only whether a value exists: the password itself is never read into the report
    $winlogon = Get-Item -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" -ErrorAction SilentlyContinue
    $plainPassword = $winlogon -and $winlogon.Property -contains "DefaultPassword"
    New-MHQCheck -Status $(if ($plainPassword) { "BAD" } else { "OK" }) -Name "Stored sign-in password" -Detail $(if ($plainPassword) { "A plain-text automatic sign-in password is stored in the registry" } else { "None" })
}

function Get-MHQStartupItems {
    <#
        .SYNOPSIS
            Lists programs and third-party tasks that run at sign-in
    #>
    foreach ($item in @(Get-CimInstance Win32_StartupCommand | Sort-Object Name)) {
        [pscustomobject]@{ Name = $item.Name; Source = $item.Location; Command = $item.Command }
    }

    foreach ($task in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -notlike "\Microsoft\*" -and "$($_.State)" -ne "Disabled" })) {
        $atSignIn = @($task.Triggers | Where-Object { $_.CimClass.CimClassName -in "MSFT_TaskLogonTrigger", "MSFT_TaskBootTrigger" })
        if ($atSignIn.Count -gt 0) {
            [pscustomobject]@{ Name = $task.TaskName; Source = "Scheduled task"; Command = (@($task.Actions.Execute) -join "; ") }
        }
    }
}

function Get-MHQRecentErrors {
    <#
        .SYNOPSIS
            Groups critical and error events by source
    #>
    param([int]$Days = 7)

    $events = @(Get-WinEvent -FilterHashtable @{ LogName = "System", "Application"; Level = 1, 2; StartTime = (Get-Date).AddDays(-$Days) } -MaxEvents 2000 -ErrorAction SilentlyContinue)
    foreach ($group in ($events | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 15)) {
        $latest = $group.Group[0]
        $message = @("$($latest.Message)" -split "`r?`n" | Where-Object { $_.Trim() })[0]
        if ("$message".Length -gt 140) { $message = $message.Substring(0, 140) + "..." }
        "{0,4}x  {1} (event {2}), last {3:MM-dd HH:mm}" -f $group.Count, $latest.ProviderName, $latest.Id, $latest.TimeCreated
        if ($message) { "       $message" }
    }
}

function Invoke-MHQSystemOverview {
    Step-WinUtilJob -Status "Reading system details" -State "Indeterminate"
    Write-MHQReport -Title "System overview" -Lines @(Get-MHQSystemOverview)
}

function Invoke-MHQHealthCheck {
    Step-WinUtilJob -Status "Checking system health" -State "Indeterminate"
    $checks = @(Get-MHQHealthChecks)
    $problems = @($checks | Where-Object { $_.Status -in "WARN", "BAD" }).Count
    $summary = if ($problems) { "$problems item(s) need attention." } else { "No problems found." }
    Write-MHQReport -Title "Health check" -Lines (@(Format-MHQCheck $checks) + "" + $summary)
}

function Invoke-MHQSecurityAudit {
    Step-WinUtilJob -Status "Checking security settings" -State "Indeterminate"
    $checks = @(Get-MHQSecurityChecks)
    $scored = @($checks | Where-Object { $_.Status -ne "INFO" })
    $passed = @($scored | Where-Object { $_.Status -eq "OK" }).Count
    Write-MHQReport -Title "Security audit" -Lines (@(Format-MHQCheck $checks) + "" + "$passed of $($scored.Count) checks passed.")
}

function Invoke-MHQStartupItems {
    Step-WinUtilJob -Status "Listing startup programs" -State "Indeterminate"
    $items = @(Get-MHQStartupItems)
    $lines = foreach ($item in $items) {
        "$($item.Name)  [$($item.Source)]"
        "    $($item.Command)"
    }
    Write-MHQReport -Title "Startup programs ($($items.Count))" -Lines $lines
    Start-Process taskmgr.exe -ArgumentList "/7 /startup"
}

function Invoke-MHQRecentErrors {
    Step-WinUtilJob -Status "Reading event logs" -State "Indeterminate"
    $lines = @(Get-MHQRecentErrors)
    if ($lines.Count -eq 0) { $lines = @("No critical or error events.") }
    Write-MHQReport -Title "Errors in the last 7 days" -Lines $lines
}

function Invoke-MHQBatteryReport {
    if (-not (Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)) {
        Write-MHQReport -Title "Battery report" -Lines "This PC has no battery."
        return
    }
    $path = Join-Path (Get-MHQBackupFolder) "Battery report $(Get-Date -Format 'yyyy-MM-dd HH-mm').html"
    Invoke-MHQProcess -FilePath "powercfg.exe" -Arguments "/batteryreport /output `"$path`""
    Start-Process $path
    Write-MHQReport -Title "Battery report" -Lines "Saved to $path"
}

function Invoke-MHQDefenderScan {
    if (-not (Get-MpComputerStatus -ErrorAction SilentlyContinue).AntivirusEnabled) {
        Write-MHQReport -Title "Defender quick scan" -Lines "Microsoft Defender is not the active antivirus on this PC, so no scan was run."
        return
    }

    Step-WinUtilJob -Status "Updating Defender definitions" -State "Indeterminate"
    try {
        Update-MpSignature -ErrorAction Stop
    } catch {
        Write-Warning "Defender definitions could not be updated: $($_.Exception.Message)"
    }

    Step-WinUtilJob -Status "Running a Defender quick scan" -State "Indeterminate"
    $started = Get-Date
    Start-MpScan -ScanType QuickScan -ErrorAction Stop
    $found = @(Get-MpThreatDetection -ErrorAction SilentlyContinue | Where-Object { $_.InitialDetectionTime -ge $started })
    $result = if ($found.Count) { "$($found.Count) threat(s) found. Open Windows Security to review them." } else { "No threats found." }
    Write-MHQReport -Title "Defender quick scan" -Lines $result
}
