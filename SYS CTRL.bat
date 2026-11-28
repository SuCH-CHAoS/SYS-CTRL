@echo off
setlocal EnableExtensions DisableDelayedExpansion
chcp 65001 >nul
title SYS CTRL - Made By SuCH CHAoS

set "SYSCTRL_SCRIPT=%~dp0SystemControl.ps1"
if not exist "%SYSCTRL_SCRIPT%" (
    echo SystemControl.ps1 is missing from this folder.
    pause
    exit /b 1
)
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference = 'Stop'; $code = [IO.File]::ReadAllText($env:SYSCTRL_SCRIPT, [Text.Encoding]::UTF8); & ([scriptblock]::Create($code))"
set "SYSCTRL_EXIT=%ERRORLEVEL%"
if not "%SYSCTRL_EXIT%"=="0" (
    echo SYS CTRL could not complete this session. See the message above.
    pause
)
endlocal & exit /b %SYSCTRL_EXIT%
