# Check the signed, merged APKs, including permissions contributed by plugins.
[CmdletBinding()]
param(
  [string]$ApkDirectory = (Join-Path $PSScriptRoot '../frontend/build/app/outputs/flutter-apk'),
  [string]$Sdk = $env:ANDROID_HOME,
  [string]$ExpectedCertificate,
  [string]$Pubspec = (Join-Path $PSScriptRoot '../frontend/pubspec.yaml')
)
$ErrorActionPreference = 'Stop'
$tools = Get-ChildItem -LiteralPath (Join-Path $Sdk 'build-tools') -Directory |
  Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
  Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
$aapt = Join-Path $tools.FullName 'aapt.exe'
$signer = Join-Path $tools.FullName 'apksigner.bat'
$version = Get-Content -LiteralPath $Pubspec | Where-Object { $_ -match '^version:' }
if ($version -notmatch '^version:\s*(\S+)\+(\d+)\s*$') { throw 'Invalid pubspec version' }
$name = $Matches[1]
$build = [int]$Matches[2]
if ($build -lt 18 -or $build -ge 1000) { throw 'Review the per-ABI version codes before release' }
foreach ($entry in @{ 'arm64-v8a'=2000; 'armeabi-v7a'=1000; 'x86_64'=4000 }.GetEnumerator()) {
  $abi = $entry.Key
  $file = Join-Path $ApkDirectory "app-$abi-release.apk"
  $info = & $aapt dump badging $file
  if ($LASTEXITCODE -or !$info) { throw "Cannot read $abi" }
  $code = $build + $entry.Value
  $identity = "package: name='com.ruyi.community.azruiyoi_community' versionCode='$code' versionName='$name'"
  if (!$info[0].StartsWith($identity)) { throw "Unexpected package or version for $abi" }
  foreach ($permission in @('INTERNET','RECORD_AUDIO')) {
    if (!($info -match "^uses-permission: name='android\.permission\.$permission'")) { throw "Missing $permission in $abi" }
  }
  if (!($info -match "^native-code:.*'$abi'")) { throw "Wrong ABI in $abi" }
  $certificates = & $signer verify --print-certs $file
  if ($LASTEXITCODE) { throw "Invalid signature for $abi" }
  $fingerprint = @($certificates -match '^Signer #\d+ certificate SHA-256 digest: ')
  if ($fingerprint.Count -ne 1) { throw 'Expected one signer' }
  $actual = $fingerprint[0].Split(':')[-1].Trim()
  if (!$ExpectedCertificate) { $ExpectedCertificate = $actual }
  if ($actual -ne $ExpectedCertificate) { throw "Signer mismatch in $abi" }
  [pscustomobject]@{ ABI=$abi; Version=$name; VersionCode=$code; Certificate=$actual; SHA256=(Get-FileHash -LiteralPath $file).Hash }
}
