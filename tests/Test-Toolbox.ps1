<#
    .SYNOPSIS
        Checks the compiled toolbox without changing Windows settings

    .DESCRIPTION
        Needs no modules and no administrator rights. Registry tweaks are applied and undone under
        HKCU:\Software\MatzkeHQ-Test, and cleanup runs in its own temporary folder. Both are removed
        at the end. Run Compile.ps1 first.

    .PARAMETER UpstreamConfig
        Path to the config folder of a winutil checkout. When given, every upstream entry has to be
        present and unchanged in the build.
#>
param([string]$UpstreamConfig)

$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$brand = Get-Content (Join-Path $root "brand.json") -Raw | ConvertFrom-Json
$script:failures = [System.Collections.Generic.List[string]]::new()
$script:passed = 0

function Assert-That([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++ } else { $script:failures.Add($Message) }
}

#region Load configs and functions from the build, without running it
$text = [IO.File]::ReadAllText((Join-Path $root "dist\$($brand.ScriptName)"))
$sync = [hashtable]::Synchronized(@{ configs = @{} })
$sync.LoggedErrors = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
foreach ($match in [regex]::Matches($text, "(?ms)^\`$sync\.configs\.(\w+) = @'\r\n(.*?)\r\n'@ \| ConvertFrom-Json")) {
    $sync.configs[$match.Groups[1].Value] = $match.Groups[2].Value | ConvertFrom-Json
}

$ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
$functions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Parent.Parent.Parent -eq $null }, $false)
. ([scriptblock]::Create(($functions.Extent.Text -join "`r`n")))
function Write-WinUtilLog { param($Level, $Component, $Message) $null = $Level, $Component, $Message }
#endregion

#region Configs
$tweaks = $sync.configs.tweaks
foreach ($preset in $sync.configs.preset.PSObject.Properties) {
    foreach ($key in $preset.Value) {
        $known = $tweaks.$key -or $sync.configs.appx.$key -or $sync.configs.feature.$key -or $sync.configs.applications.$key
        Assert-That ([bool]$known) "Preset '$($preset.Name)' names unknown entry '$key'."
    }
}
foreach ($entry in $sync.configs.toolbox.PSObject.Properties) {
    Assert-That ([bool](Get-Command $entry.Value.function -ErrorAction SilentlyContinue)) "Toolbox button '$($entry.Name)' has no function '$($entry.Value.function)'."
}
$newTweaks = @($tweaks.PSObject.Properties | Where-Object { $_.Name -match '^WPF(TweaksMHQ|MHQ)' })
foreach ($tweak in $newTweaks) {
    $entry = $tweak.Value
    Assert-That ([bool]($entry.Content -and $entry.Description -and $entry.link)) "$($tweak.Name) lacks a name, description or link."
    Assert-That ([bool]$entry.InvokeScript -eq [bool]$entry.UndoScript) "$($tweak.Name) has a script without an undo."
    foreach ($code in @($entry.InvokeScript) + @($entry.UndoScript)) {
        if (-not $code) { continue }
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$null, [ref]$errors)
        Assert-That ($errors.Count -eq 0) "$($tweak.Name) has a script that does not parse."
    }
}
$packageIds = @($sync.configs.applications.PSObject.Properties.Value.winget | Where-Object { $_ -and $_ -ne "na" })
$duplicates = @($packageIds | Group-Object | Where-Object { $_.Count -gt 1 }).Name

if ($UpstreamConfig) {
    foreach ($name in "applications", "tweaks", "feature", "preset", "appx", "dns") {
        $path = Join-Path $UpstreamConfig "$name.json"
        if (-not (Test-Path $path)) { continue }
        $upstream = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        foreach ($entry in $upstream.PSObject.Properties) {
            $key = if ($name -eq "applications") { "WPFInstall$($entry.Name)" } else { $entry.Name }
            $built = $sync.configs.$name.$key
            $expected = ($entry.Value | ConvertTo-Json -Depth 10 -Compress) -replace 'WinUtil|Winutil|MatzkeHQ Toolbox', '#' -replace '\\r\\n', '\n'
            $actual = ($built | ConvertTo-Json -Depth 10 -Compress) -replace 'WinUtil|Winutil|MatzkeHQ Toolbox', '#' -replace '\\r\\n', '\n'
            Assert-That ($expected -ceq $actual) "Upstream $name entry '$key' is missing or changed."
        }
    }
}
#endregion

#region Registry tweaks: apply, check, undo, check
$testKey = "HKCU:\Software\MatzkeHQ-Test"
function Get-TestValue($Setting) {
    $item = Get-Item -LiteralPath $Setting.Path -ErrorAction SilentlyContinue
    if ($null -eq $item -or $item.GetValueNames() -notcontains $Setting.Name) { return "<RemoveEntry>" }
    # Large DWORDs come back signed
    $value = $item.GetValue($Setting.Name)
    if ($value -is [int]) { return [string][BitConverter]::ToUInt32([BitConverter]::GetBytes($value), 0) }
    return [string]$value
}

try {
    foreach ($tweak in $newTweaks) {
        $settings = @($tweak.Value.registry | Where-Object { $_ })
        foreach ($setting in $settings) { $setting.Path = $setting.Path -replace '^(HK\w+):', "$testKey\`$1" }

        if ($tweak.Value.Type -eq "Combobox") {
            foreach ($state in ($tweak.Value.ComboItems -split '\|')) {
                Set-WinUtilRegistryComboState -Registry $settings -State $state *> $null
                foreach ($setting in $settings) {
                    Assert-That ((Get-TestValue $setting) -eq $setting.Values.$state) "$($tweak.Name) state '$state' did not set $($setting.Name)."
                }
                Assert-That ((Get-WinUtilRegistryComboState -Registry $settings) -eq $state) "$($tweak.Name) state '$state' is read back as another state."
            }
            continue
        }

        foreach ($setting in $settings) {
            if ($setting.OriginalValue -ne "<RemoveEntry>") { Set-WinUtilRegistry -Name $setting.Name -Path $setting.Path -Type $setting.Type -Value $setting.OriginalValue *> $null }
        }
        foreach ($setting in $settings) { Set-WinUtilRegistry -Name $setting.Name -Path $setting.Path -Type $setting.Type -Value $setting.Value *> $null }
        foreach ($setting in $settings) { Assert-That ((Get-TestValue $setting) -eq $setting.Value) "$($tweak.Name) did not set $($setting.Name) to $($setting.Value) (is $(Get-TestValue $setting))." }
        foreach ($setting in $settings) { Set-WinUtilRegistry -Name $setting.Name -Path $setting.Path -Type $setting.Type -Value $setting.OriginalValue *> $null }
        foreach ($setting in $settings) { Assert-That ((Get-TestValue $setting) -eq $setting.OriginalValue) "$($tweak.Name) undo left $($setting.Name) at $(Get-TestValue $setting), not $($setting.OriginalValue)." }
    }
} finally {
    if (Test-Path -LiteralPath $testKey) { Remove-Item -LiteralPath $testKey -Recurse -Force }
}
#endregion

#region Windows version guard
Assert-That (Test-MHQBuildSupported -Entry ([pscustomobject]@{ minBuild = 22000 }) -Build 26200) "A supported build was refused."
Assert-That (-not (Test-MHQBuildSupported -Entry ([pscustomobject]@{ minBuild = 22000 }) -Build 19045)) "A build below the minimum was accepted."
Assert-That (-not (Test-MHQBuildSupported -Entry ([pscustomobject]@{ maxBuild = 22000 }) -Build 26200)) "A build above the maximum was accepted."
Assert-That (Test-MHQBuildSupported -Entry ([pscustomobject]@{ Content = "x" }) -Build 10240) "An entry without limits was refused."
#endregion

#region Cleanup sandbox
$sandbox = Join-Path ([IO.Path]::GetTempPath()) "MatzkeHQ-Test-$PID"
$outside = Join-Path ([IO.Path]::GetTempPath()) "MatzkeHQ-Outside-$PID"
$handle = $null
try {
    $old = (Get-Date).AddDays(-10)
    $files = @{}
    foreach ($name in "sub\deep\old.txt", "sub\readonly.txt", "keep\locked.txt", "WinUtil_Win11ISO_1\iso.wim", "new.txt", "unpacked-today.txt") {
        $path = Join-Path $sandbox $name
        $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force
        [IO.File]::WriteAllText($path, "x" * 1000)
        $item = Get-Item -LiteralPath $path
        if ($name -ne "new.txt") { $item.LastWriteTime = $old }
        if ($name -notin "new.txt", "unpacked-today.txt") { $item.CreationTime = $old }
        $files[$name] = $path
    }
    (Get-Item -LiteralPath $files["sub\readonly.txt"]).IsReadOnly = $true
    $null = New-Item -ItemType Directory -Path (Join-Path $sandbox "empty-before"), $outside -Force
    $outsideFile = Join-Path $outside "precious.txt"
    [IO.File]::WriteAllText($outsideFile, "x")
    (Get-Item -LiteralPath $outsideFile).CreationTime = $old
    (Get-Item -LiteralPath $outsideFile).LastWriteTime = $old
    $null = New-Item -ItemType Junction -Path (Join-Path $sandbox "junction") -Target $outside
    $handle = [IO.File]::Open($files["keep\locked.txt"], "Open", "Read", "None")

    $found = @(Get-MHQCleanupFiles -Path $sandbox -MinAgeDays 1)
    Assert-That ($found.Count -eq 3) "Cleanup found $($found.Count) files instead of 3."
    Assert-That (Test-Path $files["sub\deep\old.txt"]) "Measuring deleted a file."

    $result = Remove-MHQCleanupFiles -Path $sandbox -MinAgeDays 1
    Assert-That ($result.Deleted -eq 2 -and $result.Skipped -eq 1 -and $result.Freed -eq 2000) "Cleanup reported $($result.Deleted) deleted, $($result.Skipped) skipped, $($result.Freed) bytes."
    Assert-That (-not (Test-Path (Join-Path $sandbox "sub"))) "Cleanup left an emptied folder."
    foreach ($name in "keep\locked.txt", "WinUtil_Win11ISO_1\iso.wim", "new.txt", "unpacked-today.txt") {
        Assert-That (Test-Path $files[$name]) "Cleanup deleted $name."
    }
    Assert-That (Test-Path (Join-Path $sandbox "empty-before")) "Cleanup deleted a folder it did not empty."
    Assert-That (Test-Path $outsideFile) "Cleanup followed a junction out of its folder."
    Assert-That (Test-Path $sandbox) "Cleanup deleted the target folder itself."
} finally {
    if ($handle) { $handle.Dispose() }
    $junction = Join-Path $sandbox "junction"
    if (Test-Path -LiteralPath $junction) { [IO.Directory]::Delete($junction, $false) }
    foreach ($folder in $sandbox, $outside) { if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force } }
}
#endregion

Write-Host "$($newTweaks.Count) new tweaks, $(@($tweaks.PSObject.Properties).Count) tweaks in total, $(@($sync.configs.applications.PSObject.Properties).Count) apps, $(@($sync.configs.toolbox.PSObject.Properties).Count) Toolbox tools"
if ($duplicates) { Write-Host "Note: WinGet IDs listed more than once: $($duplicates -join ', ')" }
if ($script:failures.Count -gt 0) {
    $script:failures | Select-Object -First 40 | ForEach-Object { Write-Host "FAILED: $_" -ForegroundColor Red }
    Write-Host "$($script:failures.Count) check(s) failed, $($script:passed) passed." -ForegroundColor Red
    exit 1
}
Write-Host "All $($script:passed) checks passed." -ForegroundColor Green
