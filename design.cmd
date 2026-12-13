@echo off
rem design-viewer from a terminal: "design pick", "design start -Mode branch", "design stop -Finish merge", "design status".
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0design.ps1" %*