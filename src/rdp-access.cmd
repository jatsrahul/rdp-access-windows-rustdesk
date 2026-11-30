@echo off
rem The rdp-access command. setup.cmd puts this folder on PATH.
rem Asks for administrator rights by itself (the normal Windows prompt).
set "RDPARGS=%*"
if not defined RDPARGS set "RDPARGS=status"
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%RDPARGS%' -Verb RunAs"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0rdp-access.ps1" %RDPARGS%
echo.
pause
