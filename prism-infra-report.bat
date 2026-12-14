@echo off
rem OneView Prism: Connect Tel Hub - Infra report, Windows launcher (infra/agent/README.md, Windows Server).
rem Runs prism-infra-report.ps1 from this folder with Windows PowerShell and passes on any options (-Print, -Config FILE).
rem Exits with the script's own exit code: 0 when it worked, 1 with a message on stderr when it didn't.
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0prism-infra-report.ps1" %*
exit /b %ERRORLEVEL%
