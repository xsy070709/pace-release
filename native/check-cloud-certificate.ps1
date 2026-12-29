param(
  [Parameter(Mandatory)][string]$CertificateFile,
  [switch]$PassThru
)
$ErrorActionPreference = 'Stop'
$minimumHours = 168
if ($env:PACE_PRIVATE_CLOUD_MIN_HOURS) {
  if ($env:PACE_PRIVATE_CLOUD_MIN_HOURS -notmatch '\A[0-9]+\z' -or
      ![int]::TryParse($env:PACE_PRIVATE_CLOUD_MIN_HOURS, [ref]$minimumHours)) {
    throw 'PACE_PRIVATE_CLOUD_MIN_HOURS must be a nonnegative integer'
  }
}

$path = (Resolve-Path -LiteralPath $CertificateFile).ProviderPath
$pemBytes = [IO.File]::ReadAllBytes($path)
try {
  $pem = [Text.UTF8Encoding]::new($false, $true).GetString($pemBytes)
  $match = [regex]::Match($pem, '\A(?:\uFEFF)?\s*-----BEGIN CERTIFICATE-----\s+(?<der>[A-Za-z0-9+/=\r\n]+)-----END CERTIFICATE-----\s*\z')
  if (!$match.Success) { throw 'Missing single PEM block' }
  $der = [Convert]::FromBase64String($match.Groups['der'].Value)
  if ([Security.Cryptography.X509Certificates.X509Certificate2]::GetCertContentType($der) -ne
      [Security.Cryptography.X509Certificates.X509ContentType]::Cert) { throw 'Not an X.509 certificate' }
  $cert = [Security.Cryptography.X509Certificates.X509Certificate2]::new($der)
} catch {
  throw 'Expected exactly one public X.509 certificate PEM'
}
try {
  if ([Convert]::ToBase64String($cert.RawData) -cne [Convert]::ToBase64String($der)) {
    throw 'Expected exactly one public X.509 certificate PEM'
  }
  $now = [datetime]::UtcNow
  $validFrom = $cert.NotBefore.ToUniversalTime()
  $validUntil = $cert.NotAfter.ToUniversalTime()
  if ($now -lt $validFrom) { throw "Private cloud certificate is not yet valid (starts $($validFrom.ToString('o')))" }
  if ($now -ge $validUntil) { throw "Private cloud certificate has expired (ended $($validUntil.ToString('o')))" }
  if (($validUntil - $now).TotalHours -lt $minimumHours) {
    throw "Private cloud certificate has fewer than $minimumHours hours remaining (ends $($validUntil.ToString('o')))"
  }
  if ($PassThru) {
    [pscustomobject]@{ PemBytes = $pemBytes }
  } else {
    Write-Host "Private cloud certificate valid until $($validUntil.ToString('o'))"
  }
} finally {
  $cert.Dispose()
}
