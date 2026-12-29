# Verify the actual staged APK before build.ps1 copies it to release/.
param(
  [Parameter(Mandatory)][string]$Stage,
  [string]$PreviousApk
)
$ErrorActionPreference = 'Stop'
$apk = Join-Path $Stage 'build/app/outputs/flutter-apk/app-release.apk'
$android = Join-Path $Stage 'android'
$registry = Get-Content -Raw -LiteralPath (Join-Path $android 'app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java')
if ($registry -match 'IntegrationTestPlugin|dev\.flutter\.plugins\.integration_test') {
  throw 'Release still registers integration_test'
}
foreach ($plugin in 'FilePickerPlugin','OpenFilePlugin','PathProviderPlugin','FlutterAndroidLifecyclePlugin') {
  if ($registry -notmatch "new\s+[\w.]+\.$plugin\s*\(") {
    throw "Release is missing the $plugin registration"
  }
}

# Use the same SDK as Flutter, including when ANDROID_HOME is unset.
$local = Get-Content -LiteralPath (Join-Path $android 'local.properties')
$sdk = ($local -match '^sdk\.dir=' -replace '^sdk\.dir=','' | Select-Object -First 1)
if (!$sdk) { throw 'Missing sdk.dir in android/local.properties' }
$tools = Get-ChildItem -LiteralPath (Join-Path $sdk.Replace('\\','\').Replace('\:',':') 'build-tools') -Directory |
  Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' -and
    (Test-Path -LiteralPath (Join-Path $_.FullName 'aapt.exe')) -and
    (Test-Path -LiteralPath (Join-Path $_.FullName 'apksigner.bat')) } |
  Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
if (!$tools) { throw 'Android SDK Build Tools (aapt and apksigner) required' }

function Read-PaceApk([string]$Path) {
  $certs = & (Join-Path $tools.FullName 'apksigner.bat') verify --print-certs $Path
  if ($LASTEXITCODE) { throw 'APK signature verification failed' }
  # Build Tools 36 prints "Signer #1", 37 prints "V2 Signer:".
  $signers = @($certs | ForEach-Object {
    if ($_ -match '^(?:Signer #\d+|V\d+(?:\.\d+)? Signer:) certificate SHA-256 digest: ([0-9a-f]{64})$') {
      $Matches[1]
    }
  } | Sort-Object -Unique)
  if ($signers.Count -ne 1) { throw 'Expected one APK signing certificate' }
  $info = & (Join-Path $tools.FullName 'aapt.exe') dump badging $Path
  if ($LASTEXITCODE) { throw 'Cannot read APK metadata' }
  $package = $info -match '^package: ' | Select-Object -First 1
  if ($package -cnotmatch "^package: name='com\.pace\.pace' versionCode='(\d+)' versionName='([^']+)'") {
    throw 'Unexpected PACE package or version'
  }
  [pscustomobject]@{
    VersionCode = [long]$Matches[1]
    VersionName = $Matches[2]
    Signer = $signers[0]
    Badging = $info
  }
}

$current = Read-PaceApk $apk
if ($current.Badging -match '^application-debuggable' -or
    $current.Badging -cnotcontains "native-code: 'arm64-v8a'" -or
    !($current.Badging -cmatch "^launchable-activity: name='com\.pace\.pace\.MainActivity'")) {
  throw 'Expected a non-debuggable ARM64 APK with a PACE launcher'
}
$version = "$($current.VersionName)+$($current.VersionCode)"
if (!(Select-String -LiteralPath (Join-Path $Stage 'pubspec.yaml') -Pattern "^version:\s+$([regex]::Escape($version))\s*$" -CaseSensitive -Quiet)) {
  throw "APK version $version does not match pubspec.yaml"
}
if ($PreviousApk) {
  $previous = Read-PaceApk $PreviousApk
  if ($previous.Signer -ne $current.Signer) { throw 'APK signing certificate changed' }
  if ($current.VersionCode -le $previous.VersionCode) { throw 'APK versionCode must increase for an upgrade' }
}
Write-Output "Verified com.pace.pace $version arm64-v8a, launcher, plugins and APK signature"
