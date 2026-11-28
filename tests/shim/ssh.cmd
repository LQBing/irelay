@echo off
rem tests/shim/ssh.cmd - fake ssh for offline irelay tests (Windows cmd).
rem Never connects anywhere, never runs a real ssh. Records exactly one
rem dequoted TAB-separated line per invocation and prints sentinels so a
rem missing stdout/stderr redirection in the caller is visible.
rem
rem Log line contract (three fields for the canonical restock call):
rem   ssh<TAB><host><TAB>sh -l -c 'irelay push <REF>'
rem Fields are rebuilt from %~1 %~2 ... one at a time; the raw all-args
rem token is deliberately NOT used because it keeps the surrounding quotes.
rem
rem Environment:
rem   DOCKER_LOG         append the call log here; empty or unset = no log
rem   SHIM_FAIL          when equal to the literal string "ssh", fail the call
rem   SHIM_EXIT          exit code used together with SHIM_FAIL (default 1)
rem   SHIM_SSH_EXIT      exit code for this call, independent of SHIM_FAIL
rem   SHIM_SSH_EMIT_TAG  "1" also prints MIRROR_TAG=FAKE (simulated remote push)
rem
rem Exit code precedence: SHIM_FAIL=ssh wins over SHIM_SSH_EXIT.
setlocal DisableDelayedExpansion

set "line=ssh"
set "args="
:loop
if "%~1"=="" goto argsdone
set "line=%line%	%~1"
if defined args goto append
set "args=%~1"
goto shifted
:append
set "args=%args% %~1"
:shifted
shift
goto loop

:argsdone
if not "%DOCKER_LOG%"=="" >>"%DOCKER_LOG%" echo(%line%

echo SHIM-STDOUT %args%
if "%SHIM_SSH_EMIT_TAG%"=="1" echo MIRROR_TAG=FAKE
echo SHIM-STDERR %args%>&2

set "rc=0"
if not "%SHIM_SSH_EXIT%"=="" set "rc=%SHIM_SSH_EXIT%"
if /i not "%SHIM_FAIL%"=="ssh" goto done
set "rc=1"
if not "%SHIM_EXIT%"=="" set "rc=%SHIM_EXIT%"
:done
exit /b %rc%
