function Get-MHQCleanupTargets {
    <#
        .SYNOPSIS
            Lists the folders Deep Cleanup covers

        .DESCRIPTION
            Everything here is rebuilt by Windows or the app that owns it. MinAgeDays keeps files that
            running installers may still need. Process names a program that must be closed first.
    #>
    $local = $env:LocalAppData
    $targets = @(
        @{ Name = "User temporary files"; Path = $env:TEMP; MinAgeDays = 1 }
        @{ Name = "Windows temporary files"; Path = "$env:SystemRoot\Temp"; MinAgeDays = 1 }
        @{ Name = "Old update downloads"; Path = "$env:SystemRoot\SoftwareDistribution\Download"; MinAgeDays = 14 }
        @{ Name = "App crash dumps"; Path = "$local\CrashDumps"; MinAgeDays = 0 }
        @{ Name = "Windows crash dumps"; Path = "$env:SystemRoot\Minidump"; MinAgeDays = 30 }
        @{ Name = "Error reports (user)"; Path = "$local\Microsoft\Windows\WER"; MinAgeDays = 0 }
        @{ Name = "Error reports (system)"; Path = "$env:ProgramData\Microsoft\Windows\WER"; MinAgeDays = 0 }
        @{ Name = "DirectX shader cache"; Path = "$local\D3DSCache"; MinAgeDays = 1 }
        @{ Name = "NVIDIA shader cache"; Path = "$local\NVIDIA\DXCache"; MinAgeDays = 1 }
        @{ Name = "AMD shader cache"; Path = "$local\AMD\DxCache"; MinAgeDays = 1 }
    )

    $browsers = @(
        @{ Name = "Edge cache"; Process = "msedge"; Root = "$local\Microsoft\Edge\User Data" }
        @{ Name = "Chrome cache"; Process = "chrome"; Root = "$local\Google\Chrome\User Data" }
        @{ Name = "Brave cache"; Process = "brave"; Root = "$local\BraveSoftware\Brave-Browser\User Data" }
    )
    foreach ($browser in $browsers) {
        if (-not (Test-Path -LiteralPath $browser.Root)) { continue }
        $profiles = @(Get-ChildItem -LiteralPath $browser.Root -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -eq "Default" -or $_.Name -like "Profile *" })
        foreach ($browserProfile in $profiles) {
            foreach ($cache in "Cache", "Code Cache", "GPUCache") {
                $targets += @{ Name = $browser.Name; Path = Join-Path $browserProfile.FullName $cache; MinAgeDays = 0; Process = $browser.Process }
            }
        }
    }
    foreach ($firefoxProfile in @(Get-ChildItem -LiteralPath "$local\Mozilla\Firefox\Profiles" -Directory -ErrorAction SilentlyContinue)) {
        $targets += @{ Name = "Firefox cache"; Path = Join-Path $firefoxProfile.FullName "cache2"; MinAgeDays = 0; Process = "firefox" }
    }

    foreach ($target in $targets) {
        if ($target.Path -and (Test-Path -LiteralPath $target.Path)) { [pscustomobject]$target }
    }
}

function Get-MHQCleanupFiles {
    <#
        .SYNOPSIS
            Finds the files a cleanup target would delete

        .DESCRIPTION
            Never follows junctions or symbolic links, which could lead out of the target folder.
            Skips Win11 Creator work folders, because an unfinished ISO can be resumed from them.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [int]$MinAgeDays = 0
    )

    $cutoff = [DateTime]::UtcNow.AddDays(-$MinAgeDays)
    $folders = [System.Collections.Generic.Stack[System.IO.DirectoryInfo]]::new()
    $folders.Push([System.IO.DirectoryInfo]::new($Path))

    while ($folders.Count -gt 0) {
        $folder = $folders.Pop()
        try {
            $entries = $folder.GetFileSystemInfos()
        } catch {
            continue
        }
        foreach ($entry in $entries) {
            if ($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            if ($entry -is [System.IO.DirectoryInfo]) {
                if ($entry.Name -notlike "WinUtil_*") { $folders.Push($entry) }
                continue
            }
            # A file unpacked today can carry an old write time, so its creation counts too
            if ($entry.LastWriteTimeUtc -le $cutoff -and $entry.CreationTimeUtc -le $cutoff) { $entry }
        }
    }
}

function Remove-MHQCleanupFiles {
    <#
        .SYNOPSIS
            Deletes the files of one cleanup target and reports what was freed
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [int]$MinAgeDays = 0
    )

    $freed = [long]0
    $deleted = 0
    $skipped = 0
    $touchedFolders = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in @(Get-MHQCleanupFiles -Path $Path -MinAgeDays $MinAgeDays)) {
        $size = $file.Length
        try {
            if ($file.IsReadOnly) { $file.IsReadOnly = $false }
            $file.Delete()
            $freed += $size
            $deleted++
            $null = $touchedFolders.Add($file.DirectoryName)
        } catch {
            $skipped++
        }
    }

    # Only folders this cleanup emptied, deepest first. Delete() refuses a folder that has content.
    $rootPath = [IO.Path]::GetFullPath($Path).TrimEnd("\")
    foreach ($folder in @($touchedFolders | Sort-Object Length -Descending)) {
        $current = $folder
        while ($current.Length -gt $rootPath.Length) {
            try {
                [IO.Directory]::Delete($current, $false)
            } catch {
                break
            }
            $current = [IO.Path]::GetDirectoryName($current)
        }
    }

    return [pscustomobject]@{ Freed = $freed; Deleted = $deleted; Skipped = $skipped }
}

function Format-MHQSize {
    param([long]$Bytes)

    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    return "{0:N1} MB" -f ($Bytes / 1MB)
}

function Invoke-MHQCleanupRun {
    <#
        .SYNOPSIS
            Measures or deletes every cleanup target, one result per name

        .PARAMETER Delete
            Delete the files. Without it nothing is changed.
    #>
    param([switch]$Delete)

    $targets = @(Get-MHQCleanupTargets)
    $totals = [ordered]@{}
    $notes = [System.Collections.Generic.List[string]]::new()
    $position = 0
    foreach ($target in $targets) {
        $verb = if ($Delete) { "Cleaning" } else { "Measuring" }
        Step-WinUtilJob -Status "$verb $($target.Name)" -Percent ([int](($position / [math]::Max($targets.Count, 1)) * 100))
        $position++

        if ($target.Process -and (Get-Process -Name $target.Process -ErrorAction SilentlyContinue)) {
            $note = "$($target.Name): skipped, the browser is open"
            if (-not $notes.Contains($note)) { $notes.Add($note) }
            continue
        }

        if ($Delete) {
            $result = Remove-MHQCleanupFiles -Path $target.Path -MinAgeDays $target.MinAgeDays
        } else {
            $files = @(Get-MHQCleanupFiles -Path $target.Path -MinAgeDays $target.MinAgeDays)
            $result = [pscustomobject]@{ Freed = [long]($files | Measure-Object Length -Sum).Sum; Deleted = $files.Count; Skipped = 0 }
        }

        if (-not $totals.Contains($target.Name)) {
            $totals[$target.Name] = [pscustomobject]@{ Freed = [long]0; Deleted = 0; Skipped = 0 }
        }
        $totals[$target.Name].Freed += $result.Freed
        $totals[$target.Name].Deleted += $result.Deleted
        $totals[$target.Name].Skipped += $result.Skipped
    }

    $lines = foreach ($name in $totals.Keys) {
        $inUse = if ($totals[$name].Skipped) { ", $($totals[$name].Skipped) in use" } else { "" }
        "{0,-26} {1,11}  ({2} files{3})" -f $name, (Format-MHQSize $totals[$name].Freed), $totals[$name].Deleted, $inUse
    }
    $sum = [long]($totals.Values | Measure-Object Freed -Sum).Sum
    $summary = if ($Delete) { "Freed $(Format-MHQSize $sum)." } else { "Deep Cleanup would free about $(Format-MHQSize $sum). Nothing was deleted." }
    return @($lines) + @($notes) + "" + $summary
}

function Invoke-MHQCleanupPreview {
    Write-MHQReport -Title "Cleanup preview" -Lines (Invoke-MHQCleanupRun)
}

function Invoke-MHQCleanup {
    Write-MHQReport -Title "Deep cleanup" -Lines (Invoke-MHQCleanupRun -Delete)
}

function Invoke-MHQComponentCleanup {
    Step-WinUtilJob -Status "Cleaning up the component store" -State "Indeterminate"
    # 3010 is success with a restart needed to finish
    Invoke-MHQProcess -FilePath "dism.exe" -Arguments "/Online /Cleanup-Image /StartComponentCleanup" -SuccessCodes 0, 3010
    Write-MHQReport -Title "Component store" -Lines "Superseded update components were removed."
}

function Invoke-MHQIconCacheRebuild {
    Step-WinUtilJob -Status "Rebuilding the icon cache" -State "Indeterminate"
    $cacheFolder = "$env:LocalAppData\Microsoft\Windows\Explorer"
    $removed = 0
    $locked = 0
    $null = taskkill.exe /F /IM explorer.exe 2>&1
    try {
        Start-Sleep -Seconds 1
        foreach ($file in @(Get-ChildItem -LiteralPath $cacheFolder -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(iconcache|thumbcache)_.*\.db$' })) {
            try {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
                $removed++
            } catch {
                $locked++
            }
        }
    } finally {
        # Must come back whatever happened above, or the user is left without a taskbar
        if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
    }
    $lockedText = if ($locked) { " $locked file(s) were in use and are rebuilt after the next restart." } else { "" }
    Write-MHQReport -Title "Icon cache" -Lines "Removed $removed cache file(s).$lockedText"
}

function Invoke-MHQStoreReset {
    Step-WinUtilJob -Status "Resetting the Microsoft Store cache" -State "Indeterminate"
    Invoke-MHQProcess -FilePath "wsreset.exe"
    Write-MHQReport -Title "Microsoft Store" -Lines "The Store cache was reset."
}

function Invoke-MHQRecycleBin {
    Step-WinUtilJob -Status "Emptying the Recycle Bin" -State "Indeterminate"
    $items = @((New-Object -ComObject Shell.Application).NameSpace(10).Items()).Count
    if ($items -eq 0) {
        Write-MHQReport -Title "Recycle Bin" -Lines "The Recycle Bin is already empty."
        return
    }
    Clear-RecycleBin -Force -ErrorAction Stop
    Write-MHQReport -Title "Recycle Bin" -Lines "Deleted $items item(s)."
}
