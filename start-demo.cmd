@echo off
setlocal
cd /d "%~dp0"
set "PYTHONUTF8=1"
where py >nul 2>nul
if errorlevel 1 (
  python -m pace --db demo.sqlite
) else (
  py -3 -m pace --db demo.sqlite
)
if errorlevel 1 pause
