@echo off
rem Starts the forge worker and starts it again whenever it stops (an update by hand, a crash).
rem Put a shortcut to this file in shell:startup to have it start at login. Close the window to stop it.
rem (docs/design/worker-windows.md § Installing)
setlocal
set "HERE=%~dp0"

rem worker.env, the file forge's Machines page gave you: beside this folder, or inside it.
if defined FORGE_ENV_FILE goto have_env
if exist "%HERE%..\worker.env" set "FORGE_ENV_FILE=%HERE%..\worker.env"
if defined FORGE_ENV_FILE goto have_env
if exist "%HERE%worker.env" set "FORGE_ENV_FILE=%HERE%worker.env"
if defined FORGE_ENV_FILE goto have_env
echo There is no worker.env beside this folder. Download it from the Machines page ^(New machine^)
echo and put it next to the forge-worker folder, then start this again.
exit /b 1
:have_env

if not defined FORGE_ROOT set "FORGE_ROOT=C:\forge\work"
if not exist "%FORGE_ROOT%" mkdir "%FORGE_ROOT%"

rem The worker starts without Erlang distribution (rel\env.bat.eex), so nothing connects to it and the
rem cookie is never used; the release script only insists on having one.
if not defined RELEASE_COOKIE set "RELEASE_COOKIE=forge-worker"

:run
call "%HERE%bin\forge_worker_windows.bat" start
echo.
echo The forge worker stopped (%date% %time%). Starting again in 5 seconds; close this window to stop it.
timeout /t 5 /nobreak >nul
goto run
