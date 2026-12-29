# Run in a fresh PowerShell process. All state is synthetic and local.
param(
  [string]$Python = 'python.exe',
  [string]$OpenSsl = 'openssl.exe',
  [string]$Helper = (Join-Path $PSScriptRoot 'release\Windows\assistant\pace-assistant.exe')
)
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'This test uses Windows DPAPI.' }
if (Get-Process -Name pace -ErrorAction SilentlyContinue) {
  throw 'Close PACE first. Windows uses a single application instance.'
}
$pythonPath = (Get-Command $Python -CommandType Application).Source
$sslPath = (Get-Command $OpenSsl -CommandType Application).Source
$helperPath = (Resolve-Path -LiteralPath $Helper).Path
$root = Join-Path ([IO.Path]::GetTempPath()) ("pace-win-" + [guid]::NewGuid().ToString('N'))
$config = Join-Path $root 'request.cnf'
$cert = Join-Path $root 'test.crt'
$key = Join-Path $root 'test.key'
$variables = @{
  PACE_QA_ROOT = $root
  PACE_QA_HELPER = $helperPath
  PACE_PYTHON = $pythonPath
  PACE_SYNC_SERVER_ROOT = (Split-Path -Parent $PSScriptRoot)
  PACE_CLOUD_TEST_CERT_FILE = $cert
  PACE_CLOUD_TEST_KEY_FILE = $key
  CODEX_HOME = (Join-Path $root 'empty-home')
  PYTHONUTF8 = '1'
  PYTHONDONTWRITEBYTECODE = '1'
  NO_PROXY = 'localhost,127.0.0.1'
}
$prior = @{}
foreach ($name in $variables.Keys) {
  $prior[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
New-Item -Path $root -ItemType Directory | Out-Null
Push-Location $PSScriptRoot
try {
  foreach ($name in $variables.Keys) {
    [Environment]::SetEnvironmentVariable($name, $variables[$name], 'Process')
  }
  New-Item -Path $env:CODEX_HOME -ItemType Directory | Out-Null
  $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
  try {
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
  } finally { $listener.Stop() }
  @('[req]', 'distinguished_name=loopback', '[loopback]', 'CN=127.0.0.1') |
    Set-Content -LiteralPath $config -Encoding ascii
  & $sslPath req -config $config -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' -keyout $key -out $cert 2>$null
  if ($LASTEXITCODE) { throw 'Failed to create temporary loopback certificate.' }
  $publicPin = [Convert]::ToBase64String([IO.File]::ReadAllBytes($cert))
  & flutter.bat test -d windows --no-pub --reporter expanded "--dart-define=PACE_CLOUD_ORIGIN=https://127.0.0.1:$port" "--dart-define=PACE_LOCAL_CLOUD_CERT=$publicPin" integration_test/windows_account_test.dart
  if ($LASTEXITCODE) { throw 'Windows account integration check failed.' }
} finally {
  Pop-Location
  foreach ($name in $prior.Keys) {
    [Environment]::SetEnvironmentVariable($name, $prior[$name], 'Process')
  }
  foreach ($file in @($key, $cert, $config)) {
    if (Test-Path -LiteralPath $file -PathType Leaf) { Remove-Item -LiteralPath $file -Force }
  }
  foreach ($directory in @($variables.CODEX_HOME, $root)) {
    if ((Test-Path -LiteralPath $directory -PathType Container) -and
        -not (Get-ChildItem -LiteralPath $directory -Force)) {
      Remove-Item -LiteralPath $directory
    }
  }
}
