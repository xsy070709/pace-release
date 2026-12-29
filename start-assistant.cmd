@echo off
setlocal
cd /d "%~dp0"
if exist ".venv\Scripts\python.exe" (
  ".venv\Scripts\python.exe" -m pace.wifi --bind 127.0.0.1 --assistant
) else (
  python -m pace.wifi --bind 127.0.0.1 --assistant
)
if errorlevel 1 pause
