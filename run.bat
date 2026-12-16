@echo off
chcp 65001 >nul
title 即時薪水計時器 - 系統托盤啟動器
echo 正在重啟薪水小工具，確保套用最新修復...
powershell -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process -Filter \"Name = 'powershell.exe' AND SessionId = $((Get-Process -Id $PID).SessionId)\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*tray_salary.ps1*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }"
echo 正在啟動即時薪水計時器並進駐右下角系統托盤...
start "" wscript "%~dp0啟動薪水小工具.vbs"
exit

