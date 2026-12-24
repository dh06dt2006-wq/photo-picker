@echo off
rem Windows: the first run installs, later runs open the app.
cd /d "%~dp0"
if exist .venv\da_cai goto run
py -3 -c "import sys; sys.exit(sys.version_info < (3, 11))" || (echo Python 3.11+ is required: https://www.python.org/downloads/ & pause & exit /b 1)
py -3 -m venv .venv || (pause & exit /b 1)
.venv\Scripts\python -m pip install --require-hashes -r requirements.lock || (pause & exit /b 1)
type nul > .venv\da_cai
:run
.venv\Scripts\python -m photopicker %*
if errorlevel 1 pause
