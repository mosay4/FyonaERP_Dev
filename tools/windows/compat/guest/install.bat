@echo off
rem Runs once, at the end of the Windows setup (test machine only).
rem Test-signed virtual devices; user account control back as Windows ships it.
bcdedit /set testsigning on
reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System /v EnableLUA /t REG_DWORD /d 1 /f
powershell -NoProfile -ExecutionPolicy Bypass -Command "Register-ScheduledTask FyonaLab -Force -Trigger (New-ScheduledTaskTrigger -AtLogOn) -Principal (New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest) -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries) -Action (New-ScheduledTaskAction powershell '-NoProfile -ExecutionPolicy Bypass -File C:\OEM\guest.ps1')"
shutdown /r /t 5
