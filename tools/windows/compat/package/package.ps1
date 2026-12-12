# package.ps1 <built folder> <out.msix> <identity name> <version> [-Open]
# An MSIX of FYONA signed with the lab's own certificate (test machines only).
# -Open: data is written to the real AppData, so it stays after an uninstall.
param($Source, $Out, $Name, $Version, [switch]$Open)
$ErrorActionPreference = 'Stop'
$kit = "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.0.26100.0\x64"
$dir = Join-Path $env:RUNNER_TEMP ([guid]::NewGuid())
Copy-Item $Source $dir -Recurse
Copy-Item "$PSScriptRoot\assets" $dir -Recurse
$x = (Get-Content "$PSScriptRoot\AppxManifest.xml" -Raw).Replace('@NAME@', $Name).Replace('@VERSION@', $Version)
$x = $x.Replace('@OPEN@', $(if ($Open) { '<desktop6:FileSystemWriteVirtualization>disabled</desktop6:FileSystemWriteVirtualization><desktop6:RegistryWriteVirtualization>disabled</desktop6:RegistryWriteVirtualization>' }))
$x = $x.Replace('@OPENCAP@', $(if ($Open) { '<rescap:Capability Name="unvirtualizedResources"/>' }))
Set-Content "$dir\AppxManifest.xml" $x -Encoding utf8
& "$kit\makeappx.exe" pack /o /d $dir /p $Out | Select-Object -Last 1
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& "$kit\signtool.exe" sign /fd SHA256 /sha1 $env:PACKAGE_CERT $Out | Select-Object -Last 1
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
if (-not (Test-Path $Out)) { throw "no package: $Out" }
Remove-Item $dir -Recurse -Force
