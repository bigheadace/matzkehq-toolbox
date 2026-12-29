<#
    .SYNOPSIS
        Builds the single-file MatzkeHQ Toolbox script

    .DESCRIPTION
        Joins scripts, functions, config, XAML and icons into dist\<ScriptName>, and writes the same
        bytes to dist\win so a web server can answer "irm https://matzkehq.com/win | iex" with it.

        Files in config\extra are merged into the WinUtil config of the same name. A file with no
        counterpart becomes a config of its own. Product names and addresses come from brand.json.

        Works in Windows PowerShell 5.1 and PowerShell 7.

    .PARAMETER Run
        Start the toolbox after building it
#>
param (
    [switch]$Run
)

$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$utf8 = [System.Text.UTF8Encoding]::new($false)
$newLine = "`r`n"

function Read-SourceText([string]$Path) {
    # Explicit UTF-8: Windows PowerShell reads files without a BOM as ANSI
    return [IO.File]::ReadAllText((Join-Path $root $Path), $utf8) -replace "`r?`n", $newLine
}

function ConvertTo-AsciiJson($InputObject) {
    # Escaping everything outside ASCII keeps the script intact however a server or console decodes it
    $json = ConvertTo-Json -InputObject $InputObject -Depth 10 -Compress
    return [regex]::Replace($json, '[^\x00-\x7F]', { param($match) '\u{0:x4}' -f [int][char]$match.Value })
}

function Set-RequiredText([string]$Text, [string]$Find, [string]$Replace, [string]$Reason) {
    # A silent miss after an upstream update would ship a script that still points at WinUtil
    if (-not $Text.Contains($Find)) {
        throw "Build stopped: could not find the text for '$Reason'. Upstream may have changed: $Find"
    }
    return $Text.Replace($Find, $Replace)
}

$brand = Read-SourceText "brand.json" | ConvertFrom-Json
$version = Get-Date -Format "yy.MM.dd"
$isLocalCompile = $env:GITHUB_ACTIONS -ne "true"

#region Code
$start = Read-SourceText "scripts\start.ps1"
$start = $start.Replace('#{replaceme}', $version).Replace('#{islocalcompile}', "$isLocalCompile".ToLowerInvariant())
$start = Set-RequiredText $start 'https://github.com/ChrisTitusTech/winutil/releases/latest/download/winutil.ps1' $brand.LaunchUrl "elevation address"
$start = Set-RequiredText $start '$env:LocalAppData\winutil' "`$env:LocalAppData\$($brand.DataFolder)" "data folder"

$functionText = @(Get-ChildItem -LiteralPath (Join-Path $root "functions") -Recurse -File -Filter *.ps1 |
    Sort-Object FullName |
    ForEach-Object { Read-SourceText $_.FullName.Substring($root.Length + 1) }) -join $newLine
$functionText = Set-RequiredText $functionText 'https://christitus.com/win' $brand.LaunchUrl "export command address"

$main = Read-SourceText "scripts\main.ps1"
$xaml = Read-SourceText "xaml\inputXML.xaml"

# XAML comments hold the only non-ASCII characters and nothing reads them
$xaml = [regex]::Replace($xaml, '(?s)<!--.*?-->', '')

# Only the product name in visible text changes. Function names, .NET type names, file names and
# error markers keep "WinUtil", so upstream updates merge without conflicts.
$displayName = '(?<![\w\-$.:\\/\[]|namespace |new-object )Win[Uu]til(?![\w\-]|\.\w)'
$start = [regex]::Replace($start, $displayName, $brand.Name)
$functionText = [regex]::Replace($functionText, $displayName, $brand.Name)
$main = [regex]::Replace($main, $displayName, $brand.Name)
$xaml = [regex]::Replace($xaml, $displayName, $brand.Name)
#endregion

#region Config
$configs = [ordered]@{}
foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $root "config") -File -Filter *.json | Sort-Object Name)) {
    $configs[$file.BaseName] = Read-SourceText "config\$($file.Name)" | ConvertFrom-Json
}
foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $root "config\extra") -File -Filter *.json | Sort-Object Name)) {
    $extra = Read-SourceText "config\extra\$($file.Name)" | ConvertFrom-Json
    if (-not $configs.Contains($file.BaseName)) {
        $configs[$file.BaseName] = $extra
        continue
    }
    if ($file.BaseName -eq "themes") {
        # Themes are recoloured, not extended, so every name has to exist already
        foreach ($theme in $extra.PSObject.Properties) {
            foreach ($setting in $theme.Value.PSObject.Properties) {
                if (-not $configs.themes.$($theme.Name).PSObject.Properties[$setting.Name]) {
                    throw "Build stopped: config\extra\themes.json sets unknown '$($theme.Name).$($setting.Name)'."
                }
                $configs.themes.$($theme.Name).$($setting.Name) = $setting.Value
            }
        }
        continue
    }
    foreach ($entry in $extra.PSObject.Properties) {
        if ($configs[$file.BaseName].PSObject.Properties[$entry.Name]) {
            throw "Build stopped: config\extra\$($file.Name) redefines '$($entry.Name)'."
        }
        $configs[$file.BaseName] | Add-Member -NotePropertyName $entry.Name -NotePropertyValue $entry.Value
    }
}

$applications = [ordered]@{}
foreach ($entry in $configs.applications.PSObject.Properties) {
    $applications["WPFInstall$($entry.Name)"] = $entry.Value
}
$configs["applications"] = [pscustomobject]$applications

$icons = [ordered]@{}
foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $root "config\icons") -File -Filter *.png | Sort-Object Name)) {
    $icons[$file.BaseName] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($file.FullName))
}
$configs["icons"] = [pscustomobject]$icons
$configs["brand"] = $brand

$configText = foreach ($name in $configs.Keys) {
    $json = ConvertTo-AsciiJson $configs[$name]
    if ($name -in "tweaks", "feature", "appnavigation") {
        $json = [regex]::Replace($json, $displayName, $brand.Name)
    }
    "`$sync.configs.$name = @'$newLine$json$newLine'@ | ConvertFrom-Json"
}
#endregion

$parts = @(
    $start
    $functionText
    $configText
    "`$inputXML = @'$newLine$xaml$newLine'@"
    "`$WinUtilAutounattendXml = @'$newLine$(Read-SourceText 'tools\autounattend.xml')$newLine'@"
    $main
)
$script = $parts -join $newLine

$badCharacter = [regex]::Match($script, '[^\x00-\x7F]')
if ($badCharacter.Success) {
    $lineNumber = $script.Substring(0, $badCharacter.Index).Split("`n").Count
    throw "Build stopped: non-ASCII character '$($badCharacter.Value)' on compiled line $lineNumber."
}

# The PowerShell parser does not look inside embedded C#, so a renamed type would only fail at run time
if ($script -match "(namespace|class|using) $([regex]::Escape($brand.Name))") {
    throw "Build stopped: the product name replaced a .NET type name: $($Matches[0])"
}

$parseErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseInput($script, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw "Build stopped: $($parseErrors[0].Message) (compiled line $($parseErrors[0].Extent.StartLineNumber))"
}

$dist = Join-Path $root "dist"
$null = New-Item -ItemType Directory -Path $dist -Force
$outputPath = Join-Path $dist $brand.ScriptName
[IO.File]::WriteAllText($outputPath, $script, $utf8)
[IO.File]::WriteAllText((Join-Path $dist "win"), $script, $utf8)

$hash = (Get-FileHash -LiteralPath $outputPath -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText("$outputPath.sha256", "$hash  $($brand.ScriptName)`n", $utf8)
Write-Host "Built $outputPath ($([math]::Round((Get-Item -LiteralPath $outputPath).Length / 1KB)) KB, version $version)" -ForegroundColor Green

if ($Run) {
    & $outputPath
}
