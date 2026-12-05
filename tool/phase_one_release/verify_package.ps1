# Read-only checks for a staged candidate and every file covered by its checksums.
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$PackageDir)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $PackageDir).Path
$manifestPath = Join-Path $root 'SHA256SUMS'
$files = @(Get-ChildItem -LiteralPath $root -Force -Recurse | Where-Object {
  if ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unexpected link: $($_.FullName)" }
  -not $_.PSIsContainer -and $_.FullName -ne $manifestPath
})
$actual = @{}
foreach ($file in $files) { $actual[$file.FullName.Substring($root.Length + 1).Replace('\', '/')] = $file }
$digests = @{}
foreach ($line in [IO.File]::ReadAllLines($manifestPath, [Text.Encoding]::UTF8)) {
  if ($line -cnotmatch '^([a-f0-9]{64})  (.+)$') { throw 'Malformed checksum line' }
  $digest = $Matches[1]; $relative = $Matches[2]
  if (-not $actual.ContainsKey($relative) -or $digests.ContainsKey($relative)) {
    throw "Unknown or duplicate manifest item: $relative"
  }
  if ((Get-FileHash -Algorithm SHA256 -LiteralPath $actual[$relative].FullName).Hash -ne $digest) {
    throw "SHA-256 mismatch: $relative"
  }
  $digests[$relative] = $digest
}
if ($digests.Count -ne $files.Count) { throw 'Some package files are not covered by SHA256SUMS' }
foreach ($required in @('android/jingyu-debug.apk', 'host/apps/host/bin/server.dart', 'host/apps/host/bin/init_accounts.dart', 'host/apps/host/bin/http_worker.dart', 'start-host.ps1', 'persona-sample.json', 'README.md', 'VERIFICATION.md', 'HOST-SOURCE.txt')) {
  if (-not $digests.ContainsKey($required)) { throw "Missing package entry: $required" }
}
Write-Output "SHA256SUMS_OK FILES=$($files.Count)"
