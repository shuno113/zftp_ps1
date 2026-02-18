@echo off
powershell -NoProfile -ExecutionPolicy Bypass .\ftp.ps1 %*
exit /b %ERRORLEVEL%
