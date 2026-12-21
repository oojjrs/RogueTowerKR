@echo off
setlocal DisableDelayedExpansion
if "%~1"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0Patch.ps1" -Mode Install
) else (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0Patch.ps1" -Mode Install -GameRoot "%~1"
)
set "patchExitCode=%ERRORLEVEL%"
if not "%patchExitCode%"=="0" pause
exit /b %patchExitCode%
