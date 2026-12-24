@echo off
rem Wrapper so publish-ci-status.ps1/local-ci-run.ps1 (via -GhPath) can run the fake `gh` as a
rem plain executable - same trick every other fake-gh*.cmd wrapper in this directory uses.
rem
rem Try powershell.exe first, fall back to pwsh - same reasoning as the other fake-gh*.cmd
rem wrappers: unchanged default for every host that already has powershell.exe, falls back
rem only when it's missing.
where powershell.exe >nul 2>nul
if %ERRORLEVEL% EQU 0 (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0fake-gh-statuses.ps1" %*
) else (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0fake-gh-statuses.ps1" %*
)
