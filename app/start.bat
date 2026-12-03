@echo off
REM SMC Desk - starts the web app on http://localhost:8800 (MT5 must be running)
cd /d "%~dp0"
python -m pip install -q -r requirements.txt
start "" http://localhost:8800
python -m uvicorn server:app --host 127.0.0.1 --port 8800
