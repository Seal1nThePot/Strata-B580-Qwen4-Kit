@echo off
chcp 65001 >nul
echo 正在停止 Strata 引擎并释放显存/内存...
taskkill /F /IM strata.exe >nul 2>&1
powershell -NoLogo -NoProfile -Command "$c = Get-NetTCPConnection -LocalPort 8095 -State Listen -ErrorAction SilentlyContinue; if($c){ Stop-Process -Id $c.OwningProcess -Force -ErrorAction SilentlyContinue }"
echo 已释放完毕！
pause
