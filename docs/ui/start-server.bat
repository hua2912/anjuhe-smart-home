@echo off
cd /d "%~dp0"
echo Serving this folder at http://localhost:8000/index-anjuhe-blue.html
start "" http://localhost:8000/index-anjuhe-blue.html
python -m http.server 8000
