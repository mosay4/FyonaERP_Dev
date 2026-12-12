# The checks, inside a real Windows desktop (see ../README.md).
param($Shared, [string[]]$Only = @())
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$vm = -not $Shared
for ($i = 0; $i -lt 60 -and -not ($Shared -and (Test-Path "$Shared\programs")); $i++) {
  if ($vm) { $Shared = 'Data', 'Shared' | ForEach-Object { "\\host.lan\$_" } | Where-Object { Test-Path "$_\programs" } | Select-Object -First 1 }
  if (-not $Shared) { Start-Sleep 5 }
}
$result = "$Shared\result"; New-Item -ItemType Directory $result -Force | Out-Null
if (Test-Path "$result\STARTED") { exit } # the next sign-ins
Set-Content "$result\STARTED" (Get-Date)
$lab = 'C:\fyona-lab'; New-Item -ItemType Directory $lab -Force | Out-Null
icacls $lab /grant '*S-1-1-0:(OI)(CI)F' | Out-Null
$programs = "$lab\programs"; Copy-Item "$Shared\programs" $programs -Recurse -Force
$ask = "$env:PUBLIC\fyona-check.txt"
$app = "$env:LOCALAPPDATA\Programs\FYONA ERP\fyona_flutter.exe"
$data = "$env:APPDATA\com.fyona.erp"

function Say($s) { Write-Host $s; Add-Content "$result\result.txt" $s -Encoding UTF8 }
function Check($name, [scriptblock]$body) {
  if ($Only.Count -and -not $script:wanted) { return }
  $t = Get-Date
  try {
    $note = & $body | Select-Object -Last 1
    # A question Windows put on the screen during this step is part of its result.
    $asked = @(Get-Process | Where-Object { $_.MainWindowTitle -match '^Windows Security' })
    if ($asked) { Shot "asked-$(($name -replace '\W+', '-').Substring(0, [Math]::Min(40, ($name -replace '\W+', '-').Length)))"; $asked | Stop-Process -Force -ErrorAction SilentlyContinue }
    Say "PASS  $name$(if ($note) { "  [$note]" })$(if ($asked) { "  {Windows asked: $(($asked | ForEach-Object MainWindowTitle | Select-Object -Unique) -join ', ')}" })  ($([int]((Get-Date) - $t).TotalSeconds)s)"
  }
  catch { Say "FAIL  ${name}: $($_.Exception.Message -replace '\s+', ' ')" }
}
function Part($name) { $script:wanted = $Only -contains $name; if (-not $Only.Count -or $wanted) { Say "-- $name" } }
function Shot($name) {
  Add-Type -AssemblyName System.Windows.Forms, System.Drawing
  $b = [Windows.Forms.Screen]::PrimaryScreen.Bounds
  $p = New-Object Drawing.Bitmap $b.Width, $b.Height
  $g = [Drawing.Graphics]::FromImage($p); $g.CopyFromScreen(0, 0, 0, 0, $p.Size); $g.Dispose()
  $p.Save("$lab\$name.png"); $p.Dispose(); Copy-Item "$lab\$name.png" $result -Force
}
# As the merchant runs it: the signed-in user, no administrator rights.
function AsUser($exe, $arguments, $seconds, [switch]$Leave) {
  # From the lab's folder: a task starts in System32, where nobody may write.
  $a = if ($arguments) { New-ScheduledTaskAction $exe $arguments -WorkingDirectory $lab } else { New-ScheduledTaskAction $exe -WorkingDirectory $lab }
  Register-ScheduledTask FyonaStep -Force -Action $a -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries) `
    -Principal (New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited) | Out-Null
  Start-ScheduledTask FyonaStep; Start-Sleep 2
  if ($Leave) { return }
  $end = (Get-Date).AddSeconds($seconds)
  while ((Get-ScheduledTask FyonaStep).State -eq 'Running') { if ((Get-Date) -gt $end) { throw "$exe still running after $seconds s" }; Start-Sleep 1 }
  (Get-ScheduledTaskInfo FyonaStep).LastTaskResult
}
function Stop-Fyona { Get-Process fyona_flutter -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep 2 }
function Setup($file) {
  $r = AsUser "$programs\$file" '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /TASKS=' 300
  if ($r -ne 0) { throw "setup answered $r" }
  if (-not (Test-Path $app)) { throw 'not installed' }
}
function Uninstall {
  $u = Join-Path (Split-Path $app) 'unins000.exe'
  AsUser $u '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' 120 | Out-Null
  Start-Sleep 5
  if (Test-Path $app) { throw 'still there after uninstalling' }
}
# Runs the check program in [mode]: installed by the setup, or the package.
function Run($mode, $package, $seconds = 120) {
  $log = "$lab\$(($mode + '-' + $package) -replace '\W', '-').log"
  Remove-Item $log -ErrorAction SilentlyContinue
  Set-Content $ask $mode, $log -Encoding ASCII
  if ($package) {
    $family = (Get-AppxPackage $package).PackageFamilyName
    if (-not $family) { throw "$package is not installed" }
    AsUser explorer.exe "shell:AppsFolder\$family!App" 60 | Out-Null
  } else { Register-ScheduledTask FyonaRun -Force -Action (New-ScheduledTaskAction $app -WorkingDirectory $lab) -Principal (New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited) -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries) | Out-Null; Start-ScheduledTask FyonaRun }
  $end = (Get-Date).AddSeconds($seconds)
  while (-not ((Test-Path $log) -and (Select-String $log -Pattern '^DONE' -Quiet))) {
    if ((Get-Date) -gt $end) { Copy-Item $log $result -ErrorAction SilentlyContinue; Stop-Fyona; throw "no answer in $seconds s: $(if (Test-Path $log) { Get-Content $log -Encoding UTF8 -Tail 1 } else { 'it never started' })" }
    Start-Sleep 1
  }
  Start-Sleep 1; Stop-Fyona; Copy-Item $log $result -Force
  $text = Get-Content $log -Encoding UTF8
  if ($text[-1] -ne 'DONE  ok') { throw (($text | Select-String '\[E\]|^FAIL' | Select-Object -First 3) -join ' / ') }
  $text
}
function Accounts($text) { [int](($text | Select-String 'accounts (\d+),').Matches[0].Groups[1].Value) }
function Expect($got, $want, $what) { if ("$got" -ne "$want") { throw "${what}: got $got, wanted $want" } }
function Clean { Remove-Item $data -Recurse -Force -ErrorAction SilentlyContinue }

try {
  $os = Get-CimInstance Win32_OperatingSystem
  $v = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
  Say "$($os.Caption) $($v.DisplayVersion) build $($v.CurrentBuild).$($v.UBR), $env:PROCESSOR_ARCHITECTURE; Visual C++ runtime in Windows: $(Test-Path $env:WINDIR\System32\msvcp140.dll)"
  Say "user account control: $((Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System).EnableLUA); SmartScreen: $((Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer -ErrorAction SilentlyContinue).SmartScreenEnabled); Smart App Control: $(try { (Get-MpComputerStatus).SmartAppControlState } catch { '?' })"

  Part setup
  Check 'EXE: installs for a user without administrator rights' { Setup 'product-1.0.0.exe' }
  Check 'EXE: FYONA opens and stays open' {
    (New-Object -ComObject Shell.Application).MinimizeAll()
    AsUser explorer.exe "`"$app`"" 60 | Out-Null
    Start-Sleep 30
    $p = Get-Process fyona_flutter; if (-not $p.Responding) { throw 'not responding' }
    Shot 'exe-first-screen'
    "$([int]($p.WorkingSet64 / 1MB)) MB, window «$($p.MainWindowTitle)»"
  }
  Check 'EXE: starts with Windows (registry)' {
    $run = (Get-ItemProperty HKCU:\Software\Microsoft\Windows\CurrentVersion\Run).FYONA
    if ($run -notlike '*fyona_flutter.exe*') { throw "Run key: $run" }
  }
  Stop-Fyona
  Check 'EXE: uninstalls' { Uninstall }

  Part store
  Check 'EXE: encrypted store and vault, closed and opened' {
    Clean; Setup 'check-1.0.0.exe'
    Expect (Accounts (Run write)) 1 'accounts after writing'
    $t = Run read; Expect (Accounts $t) 1 'accounts after opening again'
    if (-not ($t -match 'readable without the key: False')) { throw 'the file is readable' }
    $t | Select-String 'encrypted files' | ForEach-Object Line
  }
  Check 'EXE: an update keeps the data' { Setup 'check-2.0.0.exe'; Expect (Accounts (Run read)) 1 'accounts' }
  Check 'EXE: uninstall and install again keeps the data' { Uninstall; Setup 'check-2.0.0.exe'; Expect (Accounts (Run read)) 1 'accounts' }

  Part suites
  if ($vm) {
    Check 'a test printer in the Windows spooler' {
      $driver = 'Generic / Text Only'
      if (-not (Get-PrinterDriver -Name $driver -ErrorAction SilentlyContinue)) { Add-PrinterDriver -Name $driver }
      Add-PrinterPort -Name FYONA_TEST_9100 -PrinterHostAddress 127.0.0.1 -PortNumber 9100
      Add-Printer -Name 'FYONA POS Test' -DriverName $driver -PortName FYONA_TEST_9100
      [Environment]::SetEnvironmentVariable('FYONA_SPOOLER_PRINTER', 'FYONA POS Test', 'User')
      $env:FYONA_SPOOLER_PRINTER = 'FYONA POS Test'
    }
  }
  # A freshly installed Windows is busy with its own work (the tests give
  # each case 30 seconds): they start when it is quiet, or after ten minutes.
  for ($i = 0; $i -lt 40; $i++) {
    $busy = (Get-CimInstance Win32_Processor | Measure-Object LoadPercentage -Average).Average
    if ($busy -lt 25) { break }; Start-Sleep 15
  }
  Say "the computer's own load before the tests: $busy %"
  foreach ($s in 'desk', 'ledger', 'sync', 'printing', 'backup') {
    Check "the app's own tests: $s" { (Run "suite $s" $null 2400)[-2] -replace '^\S+ ', '' }
  }

  Part msix
  Check 'MSIX: installs once its certificate is trusted' {
    foreach ($store in 'Root', 'TrustedPeople') { Import-Certificate "$programs\package.cer" -CertStoreLocation "Cert:\LocalMachine\$store" | Out-Null }
    Add-AppxPackage "$programs\check-1.msix"
  }
  Check 'MSIX: sees the data of the EXE edition on the same computer' { Expect (Accounts (Run read FYONA.Check)) 1 'accounts' }
  Check 'MSIX: encrypted store and vault, closed and opened' {
    Remove-ItemProperty HKCU:\Software\Microsoft\Windows\CurrentVersion\Run 'FYONA check' -ErrorAction SilentlyContinue
    Clean; Expect (Accounts (Run write FYONA.Check)) 1 'accounts after writing'
    Expect (Accounts (Run read FYONA.Check)) 1 'accounts after opening again'
    "really written to $(if (Test-Path "$data\fyona_flutter\check_store") { 'AppData' } else { 'the package folder' })"
  }
  Check 'MSIX: an update keeps the data' { Add-AppxPackage "$programs\check-2.msix"; Expect (Accounts (Run read FYONA.Check)) 1 'accounts' }
  Check 'MSIX: what an uninstall leaves (finding)' {
    Get-AppxPackage FYONA.Check | Remove-AppxPackage; Start-Sleep 5
    Add-AppxPackage "$programs\check-2.msix"
    "accounts after uninstall + install: $(Accounts (Run read FYONA.Check))"
  }
  Check 'MSIX: starts with Windows through the registry (finding)' {
    "the start entry the packaged app wrote is in Windows' own list: $([bool](Get-ItemProperty HKCU:\Software\Microsoft\Windows\CurrentVersion\Run).'FYONA check')"
  }
  Check 'MSIX, data outside the package: uninstall and install again keeps the data' {
    Clean; Add-AppxPackage "$programs\open-1.msix"
    Expect (Accounts (Run write FYONA.Open)) 1 'accounts after writing'
    if (-not (Test-Path "$data\fyona_flutter\check_store")) { throw 'not in the real AppData' }
    Get-AppxPackage FYONA.Open | Remove-AppxPackage; Start-Sleep 5
    Add-AppxPackage "$programs\open-1.msix"
    Expect (Accounts (Run read FYONA.Open)) 1 'accounts after installing again'
  }
  Check 'MSIX, data outside the package: the EXE edition opens the same data' { Expect (Accounts (Run read)) 1 'accounts' }
  Check "MSIX: the app's own tests: printing" { (Run 'suite printing' FYONA.Check 900)[-2] -replace '^\S+ ', '' }
  Check 'MSIX: FYONA opens and stays open' {
    Add-AppxPackage "$programs\product.msix"
    (New-Object -ComObject Shell.Application).MinimizeAll()
    AsUser explorer.exe "shell:AppsFolder\$((Get-AppxPackage FYONA.Product).PackageFamilyName)!App" 60 | Out-Null
    Start-Sleep 30
    $p = Get-Process fyona_flutter; if (-not $p.Responding) { throw 'not responding' }
    Shot 'msix-first-screen'
  }
  Stop-Fyona

  Part scanners
  if ($vm) {
    Copy-Item "$Shared\lab" "$lab\lab" -Recurse -Force
    Check 'virtual scanners plugged in' {
      & "$lab\lab\plug.ps1" "$lab\lab" "$lab\devices.txt" 2>&1 | Out-File "$result\devices.txt" -Encoding UTF8
      foreach ($l in Get-Content "$lab\devices.txt") { $k, $x = $l -split '=', 2; [Environment]::SetEnvironmentVariable($k, $x, 'User'); Set-Item "env:$k" $x }
    }
    foreach ($form in 'EXE', 'MSIX') {
      Check "scanner lab, $form" {
        $log = "$lab\scanners-$form.log"
        $set = @{ FYONA_LAB_LOG = $log; FYONA_LAB_PLAYER = "$lab\lab\labscan.exe"; FYONA_LAB_PLUG = $(if ($form -eq 'MSIX') { 'none' } else { 'yes' }) }
        foreach ($k in $set.Keys) { [Environment]::SetEnvironmentVariable($k, $set[$k], 'User'); Set-Item "env:$k" $set[$k] }
        (New-Object -ComObject Shell.Application).MinimizeAll(); Start-Sleep 2
        if ($form -eq 'EXE') { Start-Process "$lab\lab\app\fyona_flutter.exe" }
        else {
          Add-AppxPackage "$programs\lab.msix"
          AsUser explorer.exe "shell:AppsFolder\$((Get-AppxPackage FYONA.Lab).PackageFamilyName)!App" 60 | Out-Null
        }
        $end = (Get-Date).AddMinutes(15)
        while (-not ((Test-Path $log) -and (Select-String $log -Pattern '^DONE' -Quiet))) {
          if ((Get-Date) -gt $end) { Shot "scanners-$form-stuck"; break }
          Start-Sleep 2
        }
        Start-Sleep 5; Stop-Fyona
        if (-not (Test-Path $log)) { throw 'it never started' }
        Copy-Item $log $result -Force
        $t = Get-Content $log -Encoding UTF8
        $n = { param($w) @($t | Where-Object { $_ -like "$w *" }).Count }
        if ($t[-1] -ne 'DONE  failed=0') { throw "$(& $n PASS) passed; $(($t | Where-Object { $_ -like 'FAIL *' }) -join ' / ')" }
        "$(& $n PASS) passed, $(& $n SKIP) skipped"
      }
    }
  }

  Part warning
  if ($vm) {
    Check 'what a merchant sees opening the unsigned setup from the internet (finding)' {
      $file = "$env:USERPROFILE\Downloads\FYONA-ERP-Setup.exe"
      Copy-Item "$programs\product-1.0.0.exe" $file
      Set-Content $file -Stream Zone.Identifier "[ZoneTransfer]`r`nZoneId=3`r`nHostUrl=https://example.com/FYONA-ERP-Setup.exe"
      AsUser explorer.exe "`"$file`"" 60 -Leave
      Start-Sleep 25; Shot 'unsigned-setup-from-internet'
      $seen = (Get-Process | Where-Object { $_.MainWindowTitle -or $_.Name -match 'smartscreen' } | ForEach-Object { "$($_.Name)«$($_.MainWindowTitle)»" }) -join ', '
      Stop-ScheduledTask FyonaStep -ErrorAction SilentlyContinue
      Get-Process | Where-Object { $_.Name -match 'smartscreen|FYONA-ERP-Setup' } | Stop-Process -Force -ErrorAction SilentlyContinue
      "on screen: $seen"
    }
  }
} catch { Say "FAIL  the checks themselves: $($_.Exception.Message) $($_.ScriptStackTrace -replace '\s+', ' ')" }
Say "END  failed=$(@(Get-Content "$result\result.txt" -Encoding UTF8 | Where-Object { $_ -like 'FAIL *' }).Count)"
Set-Content "$result\FINISHED" (Get-Date)
