param([Parameter(Mandatory)][string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$folder = (Resolve-Path -LiteralPath $OutputDirectory).Path
$binary = Join-Path $folder 'Windows\pace.exe'
if (!(Test-Path -LiteralPath $binary -PathType Leaf)) { throw 'Build Windows Release first.' }
$version = (Get-Item -LiteralPath $binary).VersionInfo.ProductVersion
if ($version -notmatch '^(\d+\.\d+\.\d+)\+(\d+)$') { throw "Invalid executable version: $version" }
$semver = $Matches[1]; $code = $Matches[2]
$installer = Join-Path $folder "PACE-Windows-x64-$semver-$code-Setup.exe"
if (Test-Path -LiteralPath $installer) { throw 'Refusing to overwrite an existing installer.' }
$icon = Join-Path $PSScriptRoot 'windows\runner\resources\app_icon.ico'
$template = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'PACE-Installer.iss.in'))
$iss = Join-Path $folder 'PACE-Installer.iss'
$script = $template.Replace('__VERSION__', "$semver ($code)").Replace('__FILE_VERSION__', "$semver.$code").Replace('__FILENAME_VERSION__', "$semver-$code").Replace('__SEMVER__', $semver).Replace('__ICON__', $icon)
[IO.File]::WriteAllText($iss,$script,[Text.UTF8Encoding]::new($true))
& ISCC.exe /Qp $iss
if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $installer -PathType Leaf)) { throw 'Inno Setup build failed.' }
$actual = (Get-Item -LiteralPath $installer).VersionInfo.FileVersion.Trim()
if ($actual -ne "$semver.$code") { throw "Installer version mismatch: $actual" }
Get-FileHash -LiteralPath $installer -Algorithm SHA256
