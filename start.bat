@echo off
cd /d "%~dp0"
chcp 65001 >nul
title DeepSeek Tiku Gateway - OCS Desktop

rem --- locate node.exe: portable copy first, then PATH ---
set "NODE_EXE="
if exist "%~dp0node\node.exe" set "NODE_EXE=%~dp0node\node.exe"
if not defined NODE_EXE if exist "%~dp0nodejs\node.exe" set "NODE_EXE=%~dp0nodejs\node.exe"
if not defined NODE_EXE for %%i in (node.exe) do if not "%%~$PATH:i"=="" set "NODE_EXE=%%~$PATH:i"

echo ==============================================
echo   DeepSeek Tiku Gateway for OCS Desktop
echo   Close this window to stop the service
echo ==============================================
echo.
if not defined NODE_EXE (
  echo [ERROR] node.exe not found.
  echo Install Node.js 18+ :  winget install OpenJS.NodeJS.LTS
  echo Or unzip a portable Node build into .\node\ and run again.
  echo.
  pause
  exit /b 1
)
echo Using: %NODE_EXE%
"%NODE_EXE%" server.mjs
echo.
echo Service exited with code %errorlevel%
pause