@echo off
chcp 65001 >nul
title Asari AI 注册控制台 (http://127.0.0.1:18888/)
echo 正在启动 Asari AI 注册控制台...
where python >nul 2>&1
if %errorlevel% equ 0 (
    python "%~dp0console_server.py" --port 18888 --open %*
) else (
    py -3 "%~dp0console_server.py" --port 18888 --open %*
)
pause
