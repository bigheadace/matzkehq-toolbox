function Get-MHQNetworkReport {
    <#
        .SYNOPSIS
            Tests the router, DNS, latency and, when asked, download speed
    #>
    param([switch]$SkipSpeed)

    # VPN adapters often have a gateway too. Windows uses the route with the lowest total metric.
    $route = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
        Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    $config = if ($route) { Get-NetIPConfiguration -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue }
    if (-not $config) {
        "No network connection with a router was found."
        return
    }

    $gateway = $route.NextHop
    $dnsServers = @($config.DNSServer | Where-Object { $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses })
    "Adapter      {0} ({1}, {2})" -f $config.InterfaceAlias, $config.InterfaceDescription, $config.NetAdapter.LinkSpeed
    "IP address   {0}" -f (@($config.IPv4Address.IPAddress) -join ", ")
    "DNS servers  {0}" -f ($dnsServers -join ", ")

    $ping = [System.Net.NetworkInformation.Ping]::new()
    try {
        foreach ($target in @(@("Router", $gateway), @("Cloudflare", "1.1.1.1"), @("Google", "8.8.8.8"))) {
            $times = @()
            foreach ($attempt in 1..8) {
                try {
                    $reply = $ping.Send($target[1], 1000)
                    if ("$($reply.Status)" -eq "Success") { $times += $reply.RoundtripTime }
                } catch {
                    # A failed send counts as a lost packet
                    $null = $_
                }
            }
            $loss = [math]::Round((1 - ($times.Count / 8)) * 100)
            if ($times.Count -gt 0) {
                "{0,-12} {1:N0} ms average, {2} ms worst, {3}% lost" -f $target[0], ($times | Measure-Object -Average).Average, ($times | Measure-Object -Maximum).Maximum, $loss
            } else {
                "{0,-12} no reply (it may block ping)" -f $target[0]
            }
        }
    } finally {
        $ping.Dispose()
    }

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $null = Resolve-DnsName -Name "www.microsoft.com" -Type A -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop
        "DNS lookup   {0} ms" -f $clock.ElapsedMilliseconds
    } catch {
        "DNS lookup   failed: $($_.Exception.Message)"
    }

    if ($SkipSpeed) { return }
    $bytesPerSecond = & "$env:SystemRoot\System32\curl.exe" --silent --fail --max-time 20 --output NUL --write-out "%{speed_download}" "https://speed.cloudflare.com/__down?bytes=25000000"
    # 28 is the time limit: the average speed up to that point is still valid
    if ($LASTEXITCODE -in 0, 28 -and $bytesPerSecond) {
        $megabits = [double]::Parse("$bytesPerSecond", [Globalization.CultureInfo]::InvariantCulture) * 8 / 1000000
        "Download     {0:N0} Mbit/s" -f $megabits
    } else {
        "Download     the speed test server could not be reached"
    }
}

function Get-MHQListeningPorts {
    <#
        .SYNOPSIS
            Lists programs that accept TCP connections
    #>
    $processNames = @{}
    foreach ($process in Get-Process) { $processNames[[int]$process.Id] = $process.ProcessName }

    $ports = foreach ($connection in @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue)) {
        [pscustomobject]@{
            Port = [int]$connection.LocalPort
            Program = $processNames[[int]$connection.OwningProcess]
            Reach = if ($connection.LocalAddress -in "127.0.0.1", "::1") { "this PC only" } else { "network" }
        }
    }
    return @($ports | Sort-Object Reach, Port, Program -Unique)
}

function Invoke-MHQNetworkTest {
    Step-WinUtilJob -Status "Testing the network" -State "Indeterminate"
    Write-MHQReport -Title "Network test" -Lines @(Get-MHQNetworkReport)
}

function Invoke-MHQFlushDns {
    Clear-DnsClientCache -ErrorAction Stop
    Write-MHQReport -Title "DNS" -Lines "The DNS cache was cleared."
}

function Invoke-MHQListeningPorts {
    Step-WinUtilJob -Status "Reading open ports" -State "Indeterminate"
    $lines = foreach ($port in (Get-MHQListeningPorts)) {
        "{0,6}  {1,-14} {2}" -f $port.Port, $port.Reach, $port.Program
    }
    $firewallOff = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -ne "True" }).Count -gt 0
    $note = if ($firewallOff) {
        "Windows Firewall is off for at least one network type, so other devices may reach the ports marked 'network'."
    } else {
        "Windows Firewall may still block the ports marked 'network'."
    }
    Write-MHQReport -Title "Listening ports" -Lines (@($lines) + "" + $note)
}

function Invoke-MHQBackupDrivers {
    Step-WinUtilJob -Status "Exporting drivers" -State "Indeterminate"
    $folder = Get-MHQBackupFolder -Name "Drivers"
    Invoke-MHQProcess -FilePath "pnputil.exe" -Arguments "/export-driver * `"$folder`""
    $count = @(Get-ChildItem -LiteralPath $folder -Recurse -Filter *.inf -File).Count
    Write-MHQReport -Title "Driver backup" -Lines "Saved $count driver(s) to $folder", "To restore: pnputil /add-driver `"$folder\*.inf`" /subdirs /install"
}

function Invoke-MHQBackupRegistry {
    $folder = Get-MHQBackupFolder -Name "Registry"
    $hives = [ordered]@{
        "HKCU Software" = "HKCU\Software"
        "HKCU Control Panel" = "HKCU\Control Panel"
        "HKLM Software" = "HKLM\SOFTWARE"
        "HKLM System" = "HKLM\SYSTEM"
    }
    $position = 0
    foreach ($name in $hives.Keys) {
        Step-WinUtilJob -Status "Exporting $name" -Percent ([int](($position / $hives.Count) * 100))
        $position++
        Invoke-MHQProcess -FilePath "reg.exe" -Arguments "export `"$($hives[$name])`" `"$folder\$name.reg`" /y"
    }
    Write-MHQReport -Title "Registry backup" -Lines "Saved $($hives.Count) files to $folder", "These files hold personal settings. Do not share them."
}

function Invoke-MHQBackupApps {
    Step-WinUtilJob -Status "Saving the app list" -State "Indeterminate"
    $path = Join-Path (Get-MHQBackupFolder) "Apps $(Get-Date -Format 'yyyy-MM-dd HH-mm-ss').json"
    # WinGet reports an error when any installed app is missing from its sources, so the file decides
    $null = Start-Process winget.exe -ArgumentList "export --output `"$path`" --accept-source-agreements --disable-interactivity" -NoNewWindow -Wait -PassThru -ErrorAction Stop
    if (-not (Test-Path -LiteralPath $path)) { throw "WinGet did not create the app list." }

    $saved = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    $count = @($saved.Sources | ForEach-Object { $_.Packages }).Count
    Write-MHQReport -Title "App list" -Lines "Saved $count app(s) to $path", "Apps that WinGet does not offer are not in the list."
}

function Invoke-MHQRestoreApps {
    $path = Invoke-WPFUIThread -PassThru -Parameters @{ Folder = (Get-MHQBackupFolder) } -ScriptBlock {
        param($Folder)
        Add-Type -AssemblyName PresentationFramework
        $dialog = [Microsoft.Win32.OpenFileDialog]::new()
        $dialog.Title = "Choose a saved app list"
        $dialog.Filter = "App list (*.json)|*.json"
        $dialog.InitialDirectory = $Folder
        if ($dialog.ShowDialog($sync.Form)) { $dialog.FileName }
    }
    if (-not $path) {
        Write-MHQReport -Title "Install apps" -Lines "No list was chosen."
        return
    }

    $saved = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    $count = @($saved.Sources | ForEach-Object { $_.Packages }).Count
    if ($count -eq 0) { throw "This file is not a WinGet app list." }
    if ("$(Show-WinUtilMessage -Message "Install the $count app(s) in this list?`n`n$path" -Title 'Install apps' -Button 'YesNo' -Icon 'Question')" -ne "Yes") { return }

    Step-WinUtilJob -Status "Installing $count app(s)" -State "Indeterminate"
    $process = Start-Process winget.exe -ArgumentList "import --import-file `"$path`" --ignore-unavailable --accept-package-agreements --accept-source-agreements --disable-interactivity" -NoNewWindow -Wait -PassThru -ErrorAction Stop
    if ($process.ExitCode -ne 0) {
        Write-Warning "WinGet could not install every app (exit code $($process.ExitCode)). The console shows which ones."
    }
    Write-MHQReport -Title "Install apps" -Lines "WinGet finished working through $count app(s)."
}

function Invoke-MHQOpenBackups {
    Start-Process explorer.exe -ArgumentList "`"$(Get-MHQBackupFolder)`""
}

function Invoke-MHQRestartExplorer {
    $null = taskkill.exe /F /IM explorer.exe 2>&1
    Start-Sleep -Seconds 1
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
    Write-MHQReport -Title "Explorer" -Lines "Explorer was restarted."
}

function Invoke-MHQGodMode {
    Start-Process explorer.exe -ArgumentList "shell:::{ED7BA470-8E54-465E-825C-99712043E01C}"
}

function Invoke-MHQRestartFirmware {
    if ("$env:firmware_type" -eq "Legacy") {
        throw "This PC starts in legacy BIOS mode, so Windows cannot open its firmware setup."
    }
    Invoke-MHQProcess -FilePath "$env:SystemRoot\System32\shutdown.exe" -Arguments "/r /fw /t 5"
}

function Invoke-MHQRestartRecovery {
    Invoke-MHQProcess -FilePath "$env:SystemRoot\System32\shutdown.exe" -Arguments "/r /o /t 5"
}

function Invoke-MHQTuneUp {
    <#
        .SYNOPSIS
            Runs the routine maintenance steps in order

        .DESCRIPTION
            Nothing is deleted unless the restore point step has been tried first. A step that fails is
            reported and the rest still run.
    #>
    $steps = @(
        @{ Name = "Creating a restore point"; Action = { Invoke-WinUtilTweaks "WPFTweaksRestorePoint" } }
        @{ Name = "Cleaning temporary files"; Action = { Invoke-MHQCleanup } }
        @{ Name = "Clearing the DNS cache"; Action = { Invoke-MHQFlushDns } }
        @{ Name = "Trimming SSDs"; Action = {
            $solidState = @(Get-PhysicalDisk | Where-Object { "$($_.MediaType)" -eq "SSD" })
            foreach ($volume in @($solidState | Get-Disk | Get-Partition | Where-Object { $_.DriveLetter } | Get-Volume | Where-Object { "$($_.FileSystemType)" -eq "NTFS" })) {
                Optimize-Volume -DriveLetter $volume.DriveLetter -ReTrim -ErrorAction Stop
                Write-MHQReport -Lines "Trimmed $($volume.DriveLetter):"
            }
        } }
        @{ Name = "Updating Defender definitions"; Action = {
            if ((Get-MpComputerStatus -ErrorAction SilentlyContinue).AntivirusEnabled) { Update-MpSignature -ErrorAction Stop }
        } }
        @{ Name = "Checking system health"; Action = { Invoke-MHQHealthCheck } }
    )

    $failed = [System.Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $steps.Count; $index++) {
        Step-WinUtilJob -Status "$($steps[$index].Name) ($($index + 1)/$($steps.Count))" -Percent ([int](($index / $steps.Count) * 100)) -State "Normal"
        try {
            & $steps[$index].Action
        } catch {
            $failed.Add($steps[$index].Name)
            Write-Warning "$($steps[$index].Name) failed: $($_.Exception.Message)"
        }
    }
    $summary = if ($failed.Count) { "Finished. These steps failed: $($failed -join ', ')." } else { "All steps finished." }
    Write-MHQReport -Title "Tune-up" -Lines $summary
}

function Start-MHQCompanion {
    <#
        .SYNOPSIS
            Starts another project's script in its own Windows PowerShell window

        .DESCRIPTION
            Kept out of this process on purpose: these scripts change session state and may exit.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [uri]$Uri
    )

    if ($Uri.Scheme -ne "https") { throw "Companion tools are only started over HTTPS." }
    $command = "& ([scriptblock]::Create((Invoke-RestMethod '$($Uri.AbsoluteUri)')))"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList "-NoExit -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded" -Verb RunAs
    Write-MHQReport -Title $Name -Lines "Started in its own window from $($Uri.AbsoluteUri)"
}

function Invoke-MHQRunWin11Debloat {
    Start-MHQCompanion -Name "Win11Debloat" -Uri "https://debloat.raphi.re/"
}

function Invoke-MHQRunRemoveWindowsAI {
    Start-MHQCompanion -Name "RemoveWindowsAI" -Uri "https://raw.githubusercontent.com/zoicware/RemoveWindowsAI/main/RemoveWindowsAi.ps1"
}
