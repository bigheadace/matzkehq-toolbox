# MatzkeHQ Toolbox

One toolbox for every Windows PC: install apps, debloat, tune, repair, back up and check Windows from
a single window.

Open PowerShell and run:

```powershell
irm https://matzkehq.com/win | iex
```

It asks for administrator rights. Nothing changes until you press a button.

![Toolbox tab](docs/toolbox.png)

## What it does

| Tab | Contents |
| --- | --- |
| Install | 275 apps through WinGet or Chocolatey: install, upgrade, uninstall |
| Tweaks | 127 tweaks and preferences, with seven presets |
| Config | Windows features, repairs, remote access and the classic control panels |
| Updates | Recommended, default or disabled Windows Update |
| Toolbox | Health check, security audit, cleanup, network test, backups and one-click tune-up |
| Win11 Creator | Builds a customised Windows 11 ISO or USB drive |

It is built on [winutil](https://github.com/ChrisTitusTech/winutil) by Chris Titus Tech and keeps all of
its apps, tweaks and tools. MatzkeHQ Toolbox adds:

- 58 tweaks for ads, AI features, browsers, security, gaming and Explorer, each of which can be undone
- Privacy, Gaming, Security and Developer presets
- 33 more apps
- The Toolbox tab, with 28 tools
- Greyed-out tweaks when one does not apply to your Windows version

## Before you apply tweaks

- Create a restore point. The four added presets do this first.
- Undo sets Windows defaults. It does not remember a custom value you had before.
- The Security preset turns off SMBv1 and LLMNR. Very old printers and network drives may need them.

## Run without the window

```powershell
& ([scriptblock]::Create((irm https://matzkehq.com/win))) -Preset Privacy
```

Presets: `Standard`, `Minimal`, `Advanced`, `Privacy`, `Gaming`, `Security`, `Developer`. Use
`-Config <file or URL>` to apply a selection saved with Settings > Export.

## Build

Windows PowerShell 5.1 is enough.

```powershell
.\Compile.ps1        # writes dist\matzkehq.ps1 and dist\win
.\Compile.ps1 -Run   # builds, then starts it
.\tests\Test-Toolbox.ps1
```

| Path | Purpose |
| --- | --- |
| `brand.json` | Name, website, launch address and repository |
| `config\extra` | Everything added on top of winutil: tweaks, apps, presets, colours, Toolbox buttons |
| `functions\toolbox` | The code behind the Toolbox tab |
| `hosting` | How to serve the script from your own domain |

`pester` holds winutil's own test suite. It needs Pester 6.2 and still checks some original names and
layouts, so expect failures there until it is updated.

## Licence

MIT. See [LICENSE](LICENSE) and [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
