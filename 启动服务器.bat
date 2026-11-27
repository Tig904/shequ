@echo off
chcp 65001 >nul 2>&1
title MilkStudios 服务器控制台
cd /d "%~dp0"

echo.
echo  ==================================================
echo    MilkStudios 官网服务器启动器
echo    网页 : http://172.17.208.1:8000
echo    本机 : http://127.0.0.1:8000
echo  ==================================================
echo.

if not exist "server.ps1" (
    echo  [错误] 找不到 server.ps1。
    echo         请把本脚本与 server.ps1、首页 html 放在同一文件夹。
    echo.
    pause
    exit /b 1
)

set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"

echo  正在启动（使用 Windows 自带 PowerShell，无需安装 Python）。
echo  约 2 秒后浏览器自动打开；关闭本窗口即停止服务。
echo.

"%PS%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "server.ps1"
set "CODE=%errorlevel%"

if not "%CODE%"=="0" (
    echo.
    echo  [提示] 启动失败（代码 %CODE%），常见原因：
    echo         1. 端口 8000 被占用：关闭占用程序，或改 server.ps1 顶部的 $Port
    echo         2. 执行策略被限制：右键本文件 - 属性 - 勾选“解除锁定”再试
    echo         3. 防火墙弹窗：请选择“允许”，否则其它设备访问不到 172.17.208.1
    echo.
    pause
)
