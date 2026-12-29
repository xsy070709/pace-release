param(
  [Parameter(Mandatory)][string]$OutputDirectory,
  [Parameter(Mandatory)][string]$AndroidBuildTools,
  [string]$CloudOrigin,
  [string]$PreviousApk,
  [switch]$VerifyOnly
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
$versionText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'pubspec.yaml'))
if ($versionText -notmatch '(?m)^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$') { throw 'Invalid release version in pubspec.yaml' }
$version = $Matches[1]
$code = [int]$Matches[2]
if ($code -lt 1) { throw 'Invalid build number' }
$apkName = "PACE-Android-arm64-$version.apk"
$exeName = "PACE-Windows-x64-$version-Setup.exe"
$certName = 'PACE-cloud-public-cert.pem'
$out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$toolDir = (Resolve-Path -LiteralPath $AndroidBuildTools).Path
$aapt = Join-Path $toolDir 'aapt.exe'
$signer = Join-Path $toolDir 'apksigner.bat'
foreach ($tool in @($aapt,$signer)) {
  if (!(Test-Path -LiteralPath $tool -PathType Leaf)) { throw "Missing tool: $tool" }
}
function Read-Apk([string]$Path) {
  if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Missing APK: $Path" }
  $badging = (& $aapt dump badging $Path) -join "`n"
  if ($LASTEXITCODE -ne 0 -or $badging -cnotmatch "(?m)^package: name='com\.pace\.pace' versionCode='(\d+)' versionName='(\d+\.\d+\.\d+)'") {
    throw 'APK package/version metadata invalid'
  }
  $apkCode = [int]$Matches[1]
  $apkVersion = $Matches[2]
  if ($badging -cnotmatch "(?m)^native-code: 'arm64-v8a'\s*$") { throw 'Expected ARM64-only APK' }
  if ($badging -match '(?m)^application-debuggable' -or
      $badging -cnotmatch "(?m)^launchable-activity: name='com\.pace\.pace\.MainActivity'") {
    throw 'Expected a non-debuggable APK with a PACE launcher'
  }
  $certs = & $signer verify --print-certs $Path
  if ($LASTEXITCODE -ne 0) { throw 'APK signature verification failed' }
  # Build Tools 36 uses "Signer #1", 37 uses "V2 Signer:" (or another scheme).
  # Count distinct certificates, not the signature schemes for the same key.
  $hashes = @($certs | ForEach-Object {
    if ($_ -match '^(?:Signer #\d+|V\d+(?:\.\d+)? Signer(?: #\d+)?:) certificate SHA-256 digest: ([0-9a-f]{64})\s*$') {
      $Matches[1].ToLowerInvariant()
    }
  } | Sort-Object -Unique)
  if ($hashes.Count -ne 1) { throw 'Expected exactly one APK signing certificate' }
  [pscustomobject]@{ Version = $apkVersion; Code = $apkCode; Signer = $hashes[0] }
}
$previous = $null
if ($PreviousApk) {
  $PreviousApk = (Resolve-Path -LiteralPath $PreviousApk).Path
  $previous = Read-Apk $PreviousApk
  if ($code -le $previous.Code -or [version]$version -le [version]$previous.Version) { throw 'Version and build number must both increase over previous official APK' }
}
function Check-Binaries([string]$Apk,[string]$Exe) {
  $actual = Read-Apk $Apk
  if ($actual.Version -ne $version -or $actual.Code -ne $code) { throw 'APK version differs from pubspec' }
  if ($previous -and $actual.Signer -ne $previous.Signer) { throw 'APK signer differs from previous release' }
  if (!(Test-Path -LiteralPath $Exe -PathType Leaf)) { throw 'Windows installer missing' }
  $win = (Get-Item -LiteralPath $Exe).VersionInfo
  if (([string]$win.ProductVersion).Trim() -ne $version -or
      ([string]$win.FileVersion).Trim() -ne "$version.$code") {
    throw 'Windows installer version missing or differs from pubspec'
  }
  Write-Host "Verified Android and Windows $version+$code; Android signer $($actual.Signer)"
}
function Check-Manifest([string]$Dir) {
  $expected = @($apkName,$exeName)
  if (Test-Path -LiteralPath (Join-Path $Dir $certName) -PathType Leaf) { $expected += $certName }
  $seen = @{}
  foreach ($line in Get-Content -LiteralPath (Join-Path $Dir 'SHA256SUMS.txt')) {
    if ($line -notmatch '^([a-fA-F0-9]{64})\s+\*?([^/\\]+)$') { throw 'Malformed checksum manifest' }
    $digest = $Matches[1]
    $name = $Matches[2]
    if ($name -cnotin $expected -or $seen.ContainsKey($name)) { throw 'Unexpected or duplicate checksum entry' }
    $seen[$name] = $true
    if ((Get-FileHash -LiteralPath (Join-Path $Dir $name) -Algorithm SHA256).Hash -ne $digest) { throw "Checksum mismatch: $name" }
  }
  if ($seen.Count -ne $expected.Count) { throw 'Incomplete checksum manifest' }
}
if ($VerifyOnly) {
  Check-Binaries (Join-Path $out $apkName) (Join-Path $out $exeName)
  Check-Manifest $out
  Write-Host 'Checksum manifest verified. Existing artifacts unchanged.'
  return
}
if (!$CloudOrigin -or !$PreviousApk) { throw 'Build requires fixed HTTPS CloudOrigin and previous official APK' }
if (Test-Path -LiteralPath $out) { throw 'OutputDirectory must not exist' }
$rootPath = [IO.Path]::GetFullPath($repo).TrimEnd('\','/')
if ($out.Equals($rootPath,[StringComparison]::OrdinalIgnoreCase) -or $out.StartsWith($rootPath+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'OutputDirectory must be outside the source tree' }
$sha = (& git -C $repo rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or $sha -notmatch '^[a-f0-9]{40}$') { throw 'Cannot resolve source commit' }
$dirty = & git -C $repo status --porcelain --untracked-files=normal
if ($LASTEXITCODE -ne 0 -or $dirty) { throw 'Build requires a clean source worktree' }
$changes = [IO.File]::ReadAllText((Join-Path $repo 'CHANGELOG.md'))
if ($changes -notmatch ('(?m)^## \['+[regex]::Escape($version)+'\] - \d{4}-\d{2}-\d{2}\s*$')) { throw 'Final version entry missing from CHANGELOG.md' }
$publicCert = $null
$originalCertFile = $env:PACE_PRIVATE_CLOUD_CERT_FILE
if ($originalCertFile) {
  $publicCert = & (Join-Path $PSScriptRoot 'check-cloud-certificate.ps1') -CertificateFile $originalCertFile -PassThru
}
$stage = Join-Path $env:TEMP "pace-release-bundle-$(New-Guid)"
New-Item -ItemType Directory -Path $stage | Out-Null
$android = Join-Path $stage 'android'
$windows = Join-Path $stage 'windows'
$params = @{ Platform = 'android'; Distribution = $true; CloudOrigin = $CloudOrigin; OutputDirectory = $android }
# The hardened build helper (PR #90) also checks the old package directly.
if ((Get-Command (Join-Path $PSScriptRoot 'build.ps1')).Parameters.ContainsKey('PreviousApk')) { $params.PreviousApk = $PreviousApk }
$stagedCert = $null
try {
  if ($publicCert) {
    # Keep both builds and the published PEM on the same verified bytes.
    $stagedCert = Join-Path $stage $certName
    [IO.File]::WriteAllBytes($stagedCert, $publicCert.PemBytes)
    $env:PACE_PRIVATE_CLOUD_CERT_FILE = $stagedCert
  }
  & (Join-Path $PSScriptRoot 'build.ps1') @params
  & (Join-Path $PSScriptRoot 'build.ps1') windows -Distribution -CloudOrigin $CloudOrigin -OutputDirectory $windows
} finally {
  $env:PACE_PRIVATE_CLOUD_CERT_FILE = $originalCertFile
}
& (Join-Path $PSScriptRoot 'package-windows.ps1') -OutputDirectory $windows
$apk = Join-Path $android 'PACE-Android-arm64.apk'
$exe = Join-Path $windows "PACE-Windows-x64-$version-$code-Setup.exe"
Check-Binaries $apk $exe
$bundle = Join-Path $stage 'bundle'
New-Item -ItemType Directory -Path $bundle | Out-Null
Copy-Item -LiteralPath $apk -Destination (Join-Path $bundle $apkName)
Copy-Item -LiteralPath $exe -Destination (Join-Path $bundle $exeName)
$names = @($apkName,$exeName)
if ($stagedCert) {
  Copy-Item -LiteralPath $stagedCert -Destination (Join-Path $bundle $certName)
  $names += $certName
}
$lines = foreach ($name in $names) { "$((Get-FileHash -LiteralPath (Join-Path $bundle $name) -Algorithm SHA256).Hash.ToLowerInvariant())  $name" }
[IO.File]::WriteAllLines((Join-Path $bundle 'SHA256SUMS.txt'),[string[]]$lines,[Text.UTF8Encoding]::new($false))
Check-Manifest $bundle
if (Test-Path -LiteralPath $out) { throw 'Output appeared while building; refusing to overwrite' }
New-Item -ItemType Directory -Path $out | Out-Null
foreach ($name in ($names + 'SHA256SUMS.txt')) { Copy-Item -LiteralPath (Join-Path $bundle $name) -Destination (Join-Path $out $name) }
Check-Manifest $out
Write-Host "Release bundle ready: $out; source commit: $sha. No upload or installation performed."
