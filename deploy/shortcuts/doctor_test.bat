@echo off
chcp 65001 > nul
setlocal
set "SCRIPT=%~dp0..\deploy.ps1"
where pwsh >nul 2>&1 && (pwsh -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -Env test -Action doctor) || (powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -Env test -Action doctor)
pause
