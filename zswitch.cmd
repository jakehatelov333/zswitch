@echo off
chcp 65001 >nul
node "%~dp0zswitch.js" %*
if "%~1"=="" pause
