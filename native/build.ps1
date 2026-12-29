param(
  [ValidateSet('windows','android')][string]$Platform,
  [string]$CloudOrigin,
  [switch]$Distribution,
  [string]$OutputDirectory,
  [string]$PreviousApk
)
$ErrorActionPreference='Stop'
if (!$Platform) { throw 'Specify windows or android' }
if ($PSBoundParameters.ContainsKey('PreviousApk')) {
  if ($Platform -ne 'android') { throw 'PreviousApk requires the android build' }
  if (!$PreviousApk -or !(Test-Path -LiteralPath $PreviousApk -PathType Leaf)) {
    throw 'PreviousApk must point to an existing APK'
  }
  $PreviousApk = (Resolve-Path -LiteralPath $PreviousApk).ProviderPath
}
# Resolve once against the caller's PowerShell location, before entering staging.
if ($OutputDirectory) {
  $OutputDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
}
if ($Distribution) {
  if (!$CloudOrigin) { throw 'Distribution requires a preconfigured HTTPS CloudOrigin' }
  if (!$OutputDirectory) { throw 'Distribution requires a fresh OutputDirectory' }
  if ($Platform -eq 'android') {
    foreach ($name in @('PACE_RELEASE_KEYSTORE','PACE_RELEASE_STORE_PASSWORD','PACE_RELEASE_KEY_ALIAS','PACE_RELEASE_KEY_PASSWORD')) {
      if (![Environment]::GetEnvironmentVariable($name)) { throw "Missing distribution signing variable: $name" }
    }
    if (!(Test-Path -LiteralPath $env:PACE_RELEASE_KEYSTORE -PathType Leaf)) { throw 'Release keystore not found' }
  }
  if ((Test-Path -LiteralPath $OutputDirectory) -and (Get-ChildItem -LiteralPath $OutputDirectory -Force)) {
    throw 'Distribution output directory must be empty'
  }
}
$cloudDefine = @()
if ($CloudOrigin) {
  $uri = [Uri]::new($CloudOrigin)
  if (!$uri.IsAbsoluteUri -or $uri.Scheme -ne 'https' -or !$uri.Host -or
      $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') {
    throw 'CloudOrigin must be an HTTPS origin'
  }
  $cloudDefine += "--dart-define=PACE_CLOUD_ORIGIN=$($uri.GetLeftPart([UriPartial]::Authority))"
}
if ($env:PACE_PRIVATE_CLOUD_CERT_FILE) {
  if (!$CloudOrigin) { throw 'Private certificate requires fixed CloudOrigin' }
  $publicCert = & (Join-Path $PSScriptRoot 'check-cloud-certificate.ps1') -CertificateFile $env:PACE_PRIVATE_CLOUD_CERT_FILE -PassThru
  $cloudDefine += "--dart-define=PACE_PRIVATE_CLOUD_CERT=$([Convert]::ToBase64String($publicCert.PemBytes))"
}
if ($env:PACE_PRIVATE_CLOUD_IP) {
  if (!$env:PACE_PRIVATE_CLOUD_CERT_FILE -or !$CloudOrigin) { throw 'Fixed TCP route requires exact private origin and certificate' }
  $parsed = $null
  if (![Net.IPAddress]::TryParse($env:PACE_PRIVATE_CLOUD_IP, [ref]$parsed)) { throw 'Invalid fixed TCP route IP' }
  $cloudDefine += "--dart-define=PACE_PRIVATE_CLOUD_IP=$($parsed.ToString())"
}
$root=$PSScriptRoot
$stage=Join-Path $env:TEMP "pace-flutter-$Platform-$(New-Guid)"
New-Item -ItemType Directory -Path $stage | Out-Null
Write-Output $stage
foreach($item in @('lib','pubspec.yaml','pubspec.lock')){
  Copy-Item -LiteralPath (Join-Path $root $item) -Destination $stage -Recurse
}
if($Platform -eq 'android'){
  $pub=Join-Path $stage 'pubspec.yaml'
  $original=[IO.File]::ReadAllText($pub)
  $releasePub=[regex]::Replace($original,'(?m)^  integration_test:\r?\n    sdk: flutter\r?\n','')
  if($releasePub -eq $original){throw 'Expected test-only dependency missing from release staging'}
  [IO.File]::WriteAllText($pub,$releasePub,[Text.UTF8Encoding]::new($false))
}
$dest=Join-Path $stage $Platform
& robocopy (Join-Path $root $Platform) $dest /E /XD ephemeral .gradle build .cxx /XF local.properties /NFL /NDL /NJH /NJS /NP | Out-Null
if($LASTEXITCODE -ge 8){throw 'Staging failed'}
$release=if($OutputDirectory){[IO.Path]::GetFullPath($OutputDirectory)}else{Join-Path $root 'release'}
New-Item -ItemType Directory -Force $release | Out-Null
Push-Location $stage
try {
  flutter pub get --offline
  if($LASTEXITCODE){ throw 'Run flutter pub get in native first' }
  if($Platform -eq 'windows'){
    flutter build windows --release --no-pub @cloudDefine
    if($LASTEXITCODE){ throw 'Windows build failed' }
    $windows=Join-Path $release 'Windows'
    New-Item -ItemType Directory -Force $windows | Out-Null
    Copy-Item 'build/windows/x64/runner/Release/*' $windows -Recurse -Force
    $legacyAsset=Join-Path $windows 'data/flutter_assets/assets/sample.json'
    if(Test-Path -LiteralPath $legacyAsset){Remove-Item -LiteralPath $legacyAsset}
    $repo=Split-Path $root
    $python=Join-Path $repo '.venv/Scripts/python.exe'
    & $python -m PyInstaller --noconfirm --clean --onedir --console --noupx --log-level WARN --paths $repo --name pace-assistant (Join-Path $repo 'pace/embedded.py')
    if($LASTEXITCODE){ throw 'Assistant packaging failed' }
    $helper=Join-Path $windows 'assistant'
    New-Item -ItemType Directory -Force $helper | Out-Null
    Copy-Item 'dist/pace-assistant/*' $helper -Recurse -Force
    Compress-Archive -Path "$windows/*" -DestinationPath "$release/PACE-Windows-x64.zip" -Force
  }else{
    # Only the isolated Android pubspec excludes integration_test. Keep the
    # resulting offline registry and the distribution signing requirement.
    $priorRequired = $env:PACE_RELEASE_REQUIRED
    try {
      if ($Distribution) { $env:PACE_RELEASE_REQUIRED = '1' }
      flutter build apk --release --target-platform android-arm64 --no-pub @cloudDefine
      if($LASTEXITCODE){ throw 'Android build failed' }
    } finally {
      $env:PACE_RELEASE_REQUIRED = $priorRequired
    }
    & (Join-Path $root 'check-android-release.ps1') -Stage $stage -PreviousApk $PreviousApk
    if ($Distribution -and (Get-ChildItem -LiteralPath $release -Force)) {
      throw 'Distribution output directory must still be empty'
    }
    [IO.File]::Copy((Join-Path $stage 'build/app/outputs/flutter-apk/app-release.apk'),
      (Join-Path $release 'PACE-Android-arm64.apk'), (!$Distribution))
  }
}finally{Pop-Location}
