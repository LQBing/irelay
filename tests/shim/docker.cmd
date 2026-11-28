@echo off
setlocal EnableDelayedExpansion

rem tests/shim/docker.cmd -- recording fake docker for irelay tests.
rem Appends one TAB-separated, dequoted line (subcommand then args) to
rem %DOCKER_LOG%, emits SHIM-STDOUT/SHIM-STDERR sentinels on every call, and
rem can fail on demand via SHIM_FAIL / SHIM_FAIL_ONCE. Does no real docker
rem work, parses no flags and contacts no registry.

set "TAB=	"

set "sub="
set "tabline="
set "sent="

:collect
if "%~1"=="" goto collected
if not defined sub set "sub=%~1"
if defined tabline (
    set "tabline=!tabline!!TAB!%~1"
) else (
    set "tabline=%~1"
)
if defined sent (
    set "sent=!sent! %~1"
) else (
    set "sent=%~1"
)
shift
goto collect

:collected

rem Sentinels on every call, success or failure.
rem Use leading redirection so no trailing space leaks into the stderr line.
set "outsent=SHIM-STDOUT"
set "errsent=SHIM-STDERR"
if defined sent (
    set "outsent=SHIM-STDOUT !sent!"
    set "errsent=SHIM-STDERR !sent!"
)
echo !outsent!
1>&2 echo !errsent!

rem Record the call; skip logging only when DOCKER_LOG is empty/unset.
if defined DOCKER_LOG (
    >>"!DOCKER_LOG!" echo(!tabline!
)

if defined SHIM_FAIL if "!sub!"=="!SHIM_FAIL!" goto shim_fail
if defined SHIM_FAIL_ONCE if "!sub!"=="!SHIM_FAIL_ONCE!" if not exist "!DOCKER_LOG!.once" (
    >"!DOCKER_LOG!.once" echo once
    goto shim_fail
)

exit /b 0

:shim_fail
if defined SHIM_EXIT exit /b !SHIM_EXIT!
exit /b 1
