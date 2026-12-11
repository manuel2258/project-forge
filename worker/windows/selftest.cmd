@echo off
rem Checks this machine for the forge worker: Git for Windows, Claude Code, starting each kind of
rem script, closing a tree of programs, the core limit, and file names and bytes through a checkout.
rem It reaches no network, starts no worker and prints no token or environment, so its output can be
rem pasted into a ticket as it is. Exit status 0: every check passed. (docs/design/worker-windows.md)
setlocal
set "HERE=%~dp0"

rem worker.env is read when it is there, for FORGE_CORES and FORGE_BASH; it is not needed.
if defined FORGE_ENV_FILE goto have_env
if exist "%HERE%..\worker.env" set "FORGE_ENV_FILE=%HERE%..\worker.env"
if defined FORGE_ENV_FILE goto have_env
if exist "%HERE%worker.env" set "FORGE_ENV_FILE=%HERE%worker.env"
:have_env

if not defined FORGE_ROOT set "FORGE_ROOT=%TEMP%\forge-selftest"
if not defined RELEASE_COOKIE set "RELEASE_COOKIE=forge-selftest"

call "%HERE%bin\forge_worker_windows.bat" eval "ForgeWorker.SelfTest.main()"
set "RC=%ERRORLEVEL%"

rem Opened by a double click: keep the window until a key is pressed.
echo %cmdcmdline% | find /i "/c" >nul && pause
exit /b %RC%
