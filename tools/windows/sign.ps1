# Signs files for FYONA's Windows edition (Authenticode, SHA-256, timestamped).
#   sign.ps1 <file or folder> …   signs; Microsoft's own files are left as they are
#   sign.ps1 -Check <file> …      fails unless each file is signed, whole and timestamped
# The certificate comes from the environment, never from the repository:
#   WINDOWS_SIGN_THUMBPRINT                      a certificate in the Windows store
#                                                (USB token, cloud provider, imported PFX)
#   WINDOWS_SIGN_DLIB + WINDOWS_SIGN_METADATA    Azure signing service
# See docs/WINDOWS_SIGNING_AR.md.
param([switch]$Check, [Parameter(ValueFromRemainingArguments)][string[]]$Paths)
$ErrorActionPreference = 'Stop'

$files = foreach ($p in $Paths) {
  if (Test-Path $p -PathType Container) {
    Get-ChildItem $p -Recurse -File | Where-Object Extension -in '.exe', '.dll' | ForEach-Object FullName
  } else { (Resolve-Path $p).Path }
}

if ($Check) {
  foreach ($f in $files) {
    $s = Get-AuthenticodeSignature $f
    if ($s.Status -ne 'Valid') { throw "$f : $($s.Status) $($s.StatusMessage)" }
    if (-not $s.TimeStamperCertificate) { throw "$f : no timestamp" }
    "signed  $(Split-Path $f -Leaf)  by $($s.SignerCertificate.Subject)"
  }
  exit 0
}

$signtool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\signtool.exe" |
  Sort-Object { [version]$_.Directory.Parent.Name } | Select-Object -Last 1 -ExpandProperty FullName
if (-not $signtool) { throw 'signtool.exe not found (Windows SDK)' }
$stamp = if ($env:WINDOWS_SIGN_TIMESTAMP) { $env:WINDOWS_SIGN_TIMESTAMP } else { 'http://timestamp.digicert.com' }
$with = if ($env:WINDOWS_SIGN_DLIB) {
  '/dlib', $env:WINDOWS_SIGN_DLIB, '/dmdf', $env:WINDOWS_SIGN_METADATA
} elseif ($env:WINDOWS_SIGN_THUMBPRINT) {
  '/sha1', $env:WINDOWS_SIGN_THUMBPRINT
} else { throw 'No signing certificate is set up' }

foreach ($f in $files) {
  # Only a file that nobody has signed (the setup compiler's are not ours yet).
  if ((Get-AuthenticodeSignature $f).Status -eq 'Valid') { continue }
  for ($i = 1; ; $i++) {
    & $signtool sign /q /fd SHA256 /td SHA256 /tr $stamp /d 'FYONA ERP' @with $f
    if ($LASTEXITCODE -eq 0) { break }
    if ($i -ge 4) { throw "signing failed: $f" }   # time servers are busy at times
    Start-Sleep -Seconds (5 * $i)
  }
}
