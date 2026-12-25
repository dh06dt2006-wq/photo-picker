@echo off
rem Windows: the first run installs, later runs open the app.
cd /d "%~dp0"
if exist .venv\da_cai goto run
rem Newest Python releases may not have the AI libraries yet, so pick a supported one.
set "PY="
for %%V in (3.13 3.12 3.14 3.11) do if not defined PY py -%%V -c "" >nul 2>nul && set "PY=py -%%V"
if not defined PY python -c "import sys; sys.exit(not (3, 11) <= sys.version_info[:2] <= (3, 14))" >nul 2>nul && set "PY=python"
if not defined PY (
  echo Python 3.11 - 3.14 is required. Please install 3.13: https://www.python.org/downloads/
  pause
  exit /b 1
)
%PY% -m venv --clear .venv || (pause & exit /b 1)
.venv\Scripts\python -m pip install --require-hashes -r requirements.lock || (pause & exit /b 1)
type nul > .venv\da_cai
:run
.venv\Scripts\python -m photopicker %*
if errorlevel 1 pause
