function Write-MHQReport {
    <#
        .SYNOPSIS
            Shows lines in the Toolbox output pane and sends them to the console and session log

        .PARAMETER Title
            Heading printed above the lines. Leave out to continue the previous section.

        .PARAMETER Lines
            The text to show, one entry per line
    #>
    param(
        [string]$Title,
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$Lines
    )

    $text = [System.Text.StringBuilder]::new()
    if ($Title) {
        $null = $text.AppendLine("== $Title ==  $(Get-Date -Format 'HH:mm:ss')")
    }
    foreach ($line in $Lines) {
        $null = $text.AppendLine($line)
    }

    $block = $text.ToString()
    Write-Host $block

    # One post per block: the interface thread recompiles the body on every call
    Invoke-WPFUIThread -Async -Parameters @{ Block = $block } -ScriptBlock {
        param($Block)
        if ($null -ne $sync.WPFToolboxOutput) {
            if ($sync.WPFToolboxOutput.Tag -eq "Hint") {
                $sync.WPFToolboxOutput.Clear()
                $sync.WPFToolboxOutput.Tag = $null
            }
            if ($sync.WPFToolboxOutput.Text -and $Block.StartsWith("== ")) { $sync.WPFToolboxOutput.AppendText("`r`n") }
            $sync.WPFToolboxOutput.AppendText($Block)
            $sync.WPFToolboxOutput.ScrollToEnd()
        }
    }
}

function Save-MHQReport {
    <#
        .SYNOPSIS
            Saves the text in the Toolbox output pane to a file the user picks
    #>
    if (-not $sync.WPFToolboxOutput.Text) { return }

    $dialog = [Microsoft.Win32.SaveFileDialog]::new()
    $dialog.Title = "Save report"
    $dialog.Filter = "Text file (*.txt)|*.txt"
    $dialog.FileName = "MatzkeHQ report $(Get-Date -Format 'yyyy-MM-dd HH-mm').txt"
    if ($dialog.ShowDialog($sync.Form)) {
        [IO.File]::WriteAllText($dialog.FileName, $sync.WPFToolboxOutput.Text)
    }
}

function New-MHQCheck {
    <#
        .SYNOPSIS
            Creates one result line for the health check and security audit
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet("OK", "WARN", "BAD", "INFO")]
        [string]$Status,

        [Parameter(Mandatory)]
        [string]$Name,

        [string]$Detail
    )

    return [pscustomobject]@{ Status = $Status; Name = $Name; Detail = $Detail }
}

function Format-MHQCheck {
    <#
        .SYNOPSIS
            Turns check results into aligned text lines
    #>
    param([object[]]$Checks)

    foreach ($check in $Checks) {
        "[{0,-4}] {1,-26} {2}" -f $check.Status, $check.Name, $check.Detail
    }
}

function Get-MHQRegistryValue {
    <#
        .SYNOPSIS
            Reads a registry value, or returns the default when the key or value does not exist
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Name,

        $Default = $null
    )

    $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $item -or $null -eq $item.$Name) { return $Default }
    return $item.$Name
}

function Invoke-MHQProcess {
    <#
        .SYNOPSIS
            Runs a console program, waits for it and throws when it fails

        .PARAMETER SuccessCodes
            Exit codes that count as success
    #>
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,

        [string]$Arguments,

        [int[]]$SuccessCodes = @(0)
    )

    $start = @{ FilePath = $FilePath; NoNewWindow = $true; Wait = $true; PassThru = $true; ErrorAction = "Stop" }
    if ($Arguments) { $start.ArgumentList = $Arguments }

    $process = Start-Process @start
    if ($process.ExitCode -notin $SuccessCodes) {
        throw "$([IO.Path]::GetFileName($FilePath)) failed with exit code $($process.ExitCode)."
    }
}

function Test-MHQBuildSupported {
    <#
        .SYNOPSIS
            Whether a tweak applies to this version of Windows

        .DESCRIPTION
            Tweaks can carry minBuild and maxBuild. An entry with neither applies everywhere.
    #>
    param(
        $Entry,
        [int]$Build = [Environment]::OSVersion.Version.Build
    )

    if ($Entry.minBuild -and $Build -lt [int]$Entry.minBuild) { return $false }
    if ($Entry.maxBuild -and $Build -gt [int]$Entry.maxBuild) { return $false }
    return $true
}

function Get-MHQBackupFolder {
    <#
        .SYNOPSIS
            Returns the backup folder, creating it when needed

        .PARAMETER Name
            Creates a dated subfolder with this name
    #>
    param([string]$Name)

    $folder = Join-Path ([Environment]::GetFolderPath("MyDocuments")) "MatzkeHQ Backups"
    if ($Name) {
        $folder = Join-Path $folder "$Name $(Get-Date -Format 'yyyy-MM-dd HH-mm-ss')"
    }
    $null = New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop
    return $folder
}

function Confirm-MHQAction {
    <#
        .SYNOPSIS
            Asks before a Toolbox action that deletes, restarts or downloads something
    #>
    param([string]$Button)

    $entry = $sync.configs.toolbox.$Button
    if (-not $entry.Confirm) { return $true }

    return "$(Show-WinUtilMessage -Message $entry.Confirm -Title $entry.Content -Button 'YesNo' -Icon 'Warning')" -eq "Yes"
}
