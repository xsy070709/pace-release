@echo off
setlocal
cd /d "%~dp0"
set "PYTHONUTF8=1"
set "VENV=.local\sync-venv"
if not exist "%VENV%\Scripts\python.exe" (
  where py >nul 2>nul
  if errorlevel 1 (
    python -m venv "%VENV%"
  ) else (
    py -3 -m venv "%VENV%"
  )
  if errorlevel 1 goto fail
)
set "PY=%VENV%\Scripts\python.exe"
"%PY%" -c "import tkinter,radicale,icalendar,tzdata" >nul 2>nul
if errorlevel 1 (
  "%PY%" -m pip install -r requirements-sync.txt
  if errorlevel 1 goto fail
)
echo PACE CalDAV demo - trusted private LAN only. Use synthetic events.
echo [1] Start shared calendar
echo [2] Start shared calendar with sample events (empty calendar only)
echo [3] Join another PACE computer
echo [4] Exit
choice /c 1234 /n /m "Select 1-4: "
if errorlevel 4 exit /b
if errorlevel 3 goto join
if errorlevel 2 goto sample
"%PY%" -m pace.sync --lan
goto done
:sample
"%PY%" -m pace.sync --lan --seed
goto done
:join
set "SERVER="
set /p "SERVER=Host IPv4: "
"%PY%" -c "import ipaddress,os,subprocess,sys; host=str(ipaddress.IPv4Address(os.environ['SERVER']));sys.exit(subprocess.call([sys.executable,'-m','pace.sync','--connect',host]))"
:done
if not errorlevel 1 exit /b 0
:fail
echo Start failed. Check Python 3.12, dependencies and port 5232.
pause
exit /b 1
