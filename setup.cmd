@echo off
rem rdp-access-windows: first-time setup. Asks for administrator rights by itself (the normal Windows prompt).
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Asking for administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\rdp-access.ps1" setup
echo.
pause
