@echo off
setlocal DisableDelayedExpansion
set "HVI_SCRIPT=%~dp0Start.ps1"
set "HVI_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "HVI_PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
"%HVI_PS%" -NoLogo -NoProfile -Command "try { $p=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ('-NoLogo -NoProfile -ExecutionPolicy Bypass -File '+[char]34+$env:HVI_SCRIPT+[char]34+' -Quick') -WorkingDirectory $PSHOME -Verb RunAs -Wait -PassThru -ErrorAction Stop; if (-not $p) { exit 1 }; exit $p.ExitCode } catch { exit 1 }"
set "result=%errorlevel%"
if "%result%"=="10" echo Save your work, restart Windows manually and run the launcher again.
if "%result%"=="2" echo Cancelled.
if not "%result%"=="0" if not "%result%"=="2" if not "%result%"=="10" echo Stopped. Check administrator approval and setup instructions.
pause
exit /b %result%
