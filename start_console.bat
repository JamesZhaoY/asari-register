@echo off
chcp 65001 >nul
title Asari AI 注册控制台 (http://127.0.0.1:18888/)
echo 正在启动 Asari AI 注册控制台...
start "" "http://127.0.0.1:18888/"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0console_server.ps1" -Port 18888
pause
