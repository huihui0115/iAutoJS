@echo off
setlocal
set "PYTHONIOENCODING=utf-8"
"%~dp0.venv\Scripts\python.exe" "%~dp0tools\iauto_cli.py" %*
