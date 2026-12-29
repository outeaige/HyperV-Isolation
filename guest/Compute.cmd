@echo off
setlocal DisableDelayedExpansion
set "HVI_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "HVI_PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
"%HVI_PS%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Verify-Compute.ps1"
set "HVI_RC=%errorlevel%"
echo Compute check exit code %HVI_RC%.
pause
exit /b %HVI_RC%
