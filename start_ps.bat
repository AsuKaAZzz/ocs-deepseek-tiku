@echo off
cd /d "%~dp0"
chcp 65001 >nul
title DeepSeek Tiku Gateway - PowerShell Edition
echo ==============================================
echo   DeepSeek Tiku Gateway (PowerShell)
echo   No Node.js required - uses built-in PowerShell 5.1
echo   Close this window to stop the service
echo ==============================================
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0deepseek_tiku.ps1"
echo.
echo exited with code %errorlevel%
pause