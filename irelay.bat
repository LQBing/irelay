@echo off
rem irelay.bat -- single-file Docker image relay tool (Windows cmd).
rem
rem This is the Windows port of irelay.sh. It implements CLI dispatch, the
rem frozen validation order (argument/subcommand, HOST switch, DIGEST switch,
rem DOCKER_MIRROR_REP presence, DOCKER_MIRROR_REP syntax, REF parse, encoded
rem length), reference parsing, CANON composition, tag escaping, the
rem 128-character length rule, the `push` pipeline (pull -> tag -> push) and
rem the `pull` pipeline (mirror pull, at most one relay restock over ssh with
rem its exit code ignored, one retry, then tag back to <name:tag>) -- the SAME
rem decisions and the SAME bytes of output as irelay.sh.
rem
rem stdout carries exactly two lines, `IMAGE=<canonical input ref>` then
rem `MIRROR=<REP:tag>`, and only on success.
rem Every controlled failure exits 1 with the frozen message on stderr and
rem zero bytes on stdout, and every external command's stdout is redirected to
rem stderr (`1>&2`) so the sentinels the fake docker/ssh print can never leak
rem into the contract channel.
rem
rem WHY A POWERSHELL HELPER: pure batch cannot split a reference reliably,
rem because the tag colon and the registry-port colon and the IPv6 '[' ']'
rem bracket form must all be told apart, and batch string walking needs
rem delayed expansion, which corrupts a literal '!' in the offending value
rem that the frozen message must echo byte-for-byte. One
rem `powershell -NoProfile -Command` call therefore does the validation.
rem Values are handed over through the inherited environment (IR_REF) and
rem never through `%*` or a quoted command line, so '$', '`', '*' and '!'
rem reach the checker unmangled. The script is ASCII-only; '%' is avoided
rem because cmd would expand it.
rem
rem HOW VALUES COME BACK: batch cannot read a variable the helper sets, so on
rem success the helper prints exactly ONE stdout line
rem   <normalized-REP>|<escaped-tag>|<NAME:TAG>|<IMAGE>
rem and `for /f` captures it into META. None of the four values can contain
rem '|', so it is a safe delimiter. On rejection the helper prints nothing to
rem stdout (the message goes to stderr) and exits 1, so META stays undefined
rem and the caller exits 1 -- one helper call, no second validator pass.
rem '|' and '>' are built with [char]124 / [char]62 inside the command text:
rem a literal '|' would be parsed as a pipe by cmd before PowerShell runs.
rem Dispatch and the pipelines stay in plain batch.
rem
rem CRITICAL PARITY NOTE: `Foo/bar:1` is LEGAL -- batch, like the shell
rem version, treats a non-all-lowercase first slash segment as the registry,
rem so `Foo/bar:1` means registry `foo` + image `bar:1`. Uppercase-path
rem rejection only applies to an explicit registry whose path is uppercase,
rem e.g. `registry.example.com/Foo/bar:1`.

setlocal DisableDelayedExpansion
set "IR_CHECK="

rem ---- dispatch: push/pull (exactly one REF) or --check (no REF) -----------
rem -h in the SUBCOMMAND position is a usage error; `push -h` reaches the
rem parser and becomes an invalid reference.
if "%~1"=="" goto usage
set "SUB=%~1"
shift
if "%SUB%"=="push" goto subok
if "%SUB%"=="pull" goto subok
if "%SUB%"=="--check" goto checkok
goto usage

:checkok
if not "%~1"=="" goto usage
if not "%1"=="" goto usage
set "IR_CHECK=1"
goto run_helper

:subok
if not "%~1"=="" goto have_ref
if "%1"=="" goto usage
:have_ref
set "IR_REF=%~1"
shift
if not "%~1"=="" goto usage
if not "%1"=="" goto usage

:run_helper
rem Config precedence (non-empty env > config file > default) is applied by
rem :load_config BEFORE the helper runs, so config values reach the same
rem validator as environment values and DOCKER_TRANSPORT_SERVER_HOST is set
rem in this process for the pull pipeline.
call :load_config
if defined CFG_ERR exit /b 1

rem ---- frozen validation order, parsers and tag encoding ----------------
rem One helper call. META = "<normalized-REP>|<escaped-tag>|<NAME:TAG>";
rem the line ends with exit 0 inside the helper and nothing is printed on any
rem rejection, so an undefined META means "controlled failure, already
rem reported on stderr" and the caller must exit 1.
set "META="
for /f "usebackq delims=" %%L in (`powershell -NoProfile -Command "$ErrorActionPreference='Stop';function Fail([string]$m){[Console]::Error.WriteLine($m);exit 1};function FailRef([string]$v){Fail ('irelay: invalid reference: '+$v)};function FailRep([string]$v){Fail ('irelay: invalid DOCKER_MIRROR_REP: '+$v)};function LowerAscii([string]$s){$b=New-Object System.Text.StringBuilder;foreach($ch in $s.ToCharArray()){$c=[int]$ch;if($c -ge 65 -and $c -le 90){[void]$b.Append([char]($c+32))}else{[void]$b.Append($ch)}};return $b.ToString()};function EscCanon([string]$s){$b=New-Object System.Text.StringBuilder;foreach($ch in $s.ToCharArray()){$q=[string]$ch;if($q -ceq '_'){[void]$b.Append('__')}elseif($q -ceq '/'){[void]$b.Append('_s')}elseif($q -ceq ':'){[void]$b.Append('_c')}elseif($q -ceq '['){[void]$b.Append('_b')}elseif($q -ceq ']'){[void]$b.Append('_e')}elseif($q -ceq '@'){[void]$b.Append('_a')}else{[void]$b.Append($ch)}};return $b.ToString()};function ValidHost([string]$h){if([string]::IsNullOrEmpty($h)){return $false};if($h.StartsWith('.') -or $h.EndsWith('.')){return $false};foreach($l in $h.Split('.')){if($l -eq ''){return $false};if($l -notmatch '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$'){return $false}};return $true};function ValidDomain([string]$d){if([string]::IsNullOrEmpty($d)){return $false};if($d.StartsWith('[')){$cl=$d.IndexOf(']');if($cl -lt 0){return $false};$ins=$d.Substring(1,$cl-1);$aft=$d.Substring($cl+1);if($ins -eq ''){return $false};if($ins -notmatch '^[0-9A-Fa-f:]+$'){return $false};if(-not $ins.Contains(':')){return $false};if($aft -eq ''){return $true};if($aft.StartsWith(':')){$p=$aft.Substring(1);if($p -eq '' -or $p -notmatch '^[0-9]+$'){return $false};return $true};return $false};if($d.Contains(':')){$lc=$d.LastIndexOf(':');$h=$d.Substring(0,$lc);$p=$d.Substring($lc+1);if($h -eq '' -or $h.Contains(':')){return $false};if($p -eq '' -or $p -notmatch '^[0-9]+$'){return $false};return (ValidHost $h)};return (ValidHost $d)};function ValidComponent([string]$c){if([string]::IsNullOrEmpty($c)){return $false};if($c -cnotmatch '^[a-z0-9._-]+$'){return $false};if($c -cmatch '^[._-]' -or $c -cmatch '[._-]$'){return $false};$i=0;while($i -lt $c.Length){if($c[$i] -cnotmatch '[a-z0-9]'){return $false};while($i -lt $c.Length -and $c[$i] -cmatch '[a-z0-9]'){$i++};if($i -ge $c.Length){break};if($c[$i] -eq '.'){$i++}elseif($c[$i] -eq '_'){$i++;if($i -lt $c.Length -and $c[$i] -eq '_'){$i++}}elseif($c[$i] -eq '-'){while($i -lt $c.Length -and $c[$i] -eq '-'){$i++}}else{return $false};if($i -ge $c.Length){return $false};if($c[$i] -cnotmatch '[a-z0-9]'){return $false}};return $true};$r=$env:IR_REF;if($null -eq $r){$r=''};$hs=$env:DOCKER_MIRROR_TAG_INCLUDE_HOST;if([string]::IsNullOrEmpty($hs)){$hs='0'};if($hs -ne '0' -and $hs -ne '1'){Fail ('irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_HOST: '+$hs)};$dg=$env:DOCKER_MIRROR_TAG_INCLUDE_DIGEST;if([string]::IsNullOrEmpty($dg)){$dg='0'};if($dg -ne '0' -and $dg -ne '1'){Fail ('irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_DIGEST: '+$dg)};$rep=$env:DOCKER_MIRROR_REP;if([string]::IsNullOrEmpty($rep)){Fail 'irelay: DOCKER_MIRROR_REP is required'};if($rep.Contains('@')){FailRep $rep};$sl=$rep.IndexOf('/');if($sl -lt 0){FailRep $rep};$rf=$rep.Substring(0,$sl);$rr=$rep.Substring($sl+1);$rfl=LowerAscii $rf;if(-not ($rfl.Contains('.') -or $rfl.Contains(':') -or $rfl -ceq 'localhost')){FailRep $rep};$rl=$rr.Substring($rr.LastIndexOf('/')+1);if($rl.Contains(':')){FailRep $rep};if(-not $rr.Contains('/')){FailRep $rep};$reg=$rfl;if(-not (ValidDomain $reg)){FailRep $rep};if($rr -cmatch '[A-Z]'){FailRep $rep};foreach($cmp in $rr.Split('/')){if(-not (ValidComponent $cmp)){FailRep $rep}};if(($reg.Length+1+$rr.Length) -gt 255){FailRep $rep};$chk=$env:IR_CHECK;if($chk -eq '1'){[Console]::Out.WriteLine('OK');exit 0};if($r.StartsWith('-')){FailRef $r};if($r -eq ''){FailRef $r};if($r -cmatch '^[a-f0-9]{64}$'){FailRef $r};$nd=$false;$hex='';$at=$r.IndexOf('@');if($at -ge 0){$nt=$r.Substring(0,$at);$dd=$r.Substring($at+1);if($dd.Contains('@')){FailRef $r};if(-not $dd.StartsWith('sha256:')){FailRef $r};$hex=$dd.Substring(7);if($hex.Length -ne 64){FailRef $r};if($hex -cnotmatch '^[0-9A-Fa-f]+$'){FailRef $r};$hex=LowerAscii $hex;$nd=$true}else{$nt=$r};$ls=$nt.LastIndexOf('/');if($ls -ge 0){$lseg=$nt.Substring($ls+1)}else{$lseg=$nt};$ci=$lseg.LastIndexOf(':');if($ci -ge 0){$tag=$lseg.Substring($ci+1);if($tag -eq ''){FailRef $r};if($ls -ge 0){$nm=$nt.Substring(0,$ls+1+$ci)}else{$nm=$nt.Substring(0,$ci)}}else{$nm=$nt;$tag='latest'};$sl2=$nm.IndexOf('/');if($sl2 -ge 0){$fe=$nm.Substring(0,$sl2);$rp=$nm.Substring($sl2+1);$isdom=($fe.Contains('.') -or $fe.Contains(':') -or ($fe -ceq 'localhost'));if(-not $isdom){if((LowerAscii $fe) -cne $fe){$isdom=$true}};if($isdom){$dom=$fe;$path=$rp}else{$dom='docker.io';$path=$nm}}else{$dom='docker.io';$path=$nm};$dom=LowerAscii $dom;if($dom -ceq 'index.docker.io'){$dom='docker.io'};if(-not (ValidDomain $dom)){FailRef $r};if($dom -ceq 'docker.io'){if(-not $path.Contains('/')){if($path -ne ''){$path='library/'+$path}}};if($path -eq ''){FailRef $r};if($path -cmatch '[A-Z]'){FailRef $r};if($path.StartsWith('/') -or $path.EndsWith('/') -or $path.Contains('//')){FailRef $r};foreach($cmp in $path.Split('/')){if(-not (ValidComponent $cmp)){FailRef $r}};if(($dom.Length+1+$path.Length) -gt 255){FailRef $r};if($tag.Length -gt 128){FailRef $r};if($tag -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'){FailRef $r};$cb='';if($hs -eq '1'){$cb=$dom+'/'+$path+':'+$tag}else{$cb=$path+':'+$tag};if($nd -and ($dg -eq '1')){$cb=$cb+'@sha256:'+$hex};$ce=EscCanon $cb;$cl=$ce.Length;if($cl -gt 128){if((-not $nd) -or ($dg -ne '1')){Fail ('irelay: mirror tag too long: '+$cl+' '+[char]62+' 128')};$ndel=$cl-128;if((64-$ndel) -lt 12){Fail ('irelay: mirror tag too long: '+$cl+' '+[char]62+' 128')};$ce=$ce.Substring(0,128)};$sep=[string][char]124;$img=$dom+'/'+$path+':'+$tag;if($nd){$img=$img+'@sha256:'+$hex};[Console]::Out.WriteLine(($reg+'/'+$rr)+$sep+$ce+$sep+($dom+'/'+$path+':'+$tag)+$sep+$img);exit 0"`) do set "META=%%L"
if not defined META exit /b 1

rem --check: the helper printed OK to stdout on success and nothing on
rem failure (META undefined, already exited above); no REF, no docker.
if "%IR_CHECK%"=="1" goto check_done

rem ---- split META (REP | TAG | NAME:TAG | IMAGE) --------------------------
rem A non-empty REP guarantees the helper validated DOCKER_MIRROR_REP, so an
rem empty TAG here can only be a truncated line; treat it as a failure rather
rem than run docker with a wrong destination.
set "REP="
set "TAG="
set "NAMETAG="
set "IMG="
for /f "tokens=1,2,3,4 delims=|" %%A in ("%META%") do (
    set "REP=%%A"
    set "TAG=%%B"
    set "NAMETAG=%%C"
    set "IMG=%%D"
)
if not defined TAG exit /b 1
set "MIRROR=%REP%:%TAG%"

if "%SUB%"=="push" goto push_image
goto pull_image

rem ---- push: pull REF as given -> tag it to MIRROR -> push MIRROR ---------
rem Every docker stdout is redirected to stderr (1>&2) so stdout carries only
rem the final IMAGE / MIRROR lines. The first failing step stops the pipeline
rem with its frozen message; nothing reaches stdout on any failure.
:push_image
call docker pull "%IR_REF%" 1>&2
if errorlevel 1 goto push_pull_failed
call docker tag "%IR_REF%" "%MIRROR%" 1>&2
if errorlevel 1 goto push_tag_failed
call docker push "%MIRROR%" 1>&2
if errorlevel 1 goto push_push_failed
echo IMAGE=%IMG%
echo MIRROR=%MIRROR%
exit /b 0

:push_pull_failed
1>&2 echo irelay: docker pull failed: %IR_REF%
exit /b 1

:push_tag_failed
1>&2 echo irelay: docker tag failed: %IR_REF% -^> %MIRROR%
exit /b 1

:push_push_failed
1>&2 echo irelay: docker push failed: %MIRROR%
exit /b 1

rem ---- pull: pull MIRROR, one restock, one retry, tag back to NAME:TAG ----
rem A miss with a configured relay host runs the canonical restock
rem   ssh "<HOST>" "sh -l -c 'irelay push <REF>'"
rem exactly once with its stdout on stderr and its exit code deliberately
rem discarded (the following docker pull owns the next errorlevel). The retry
rem happens exactly once; a still-failing pull exits 1. No host means an
rem immediate exit 1. ssh never exports anything: the relay must use its own
rem login environment.
:pull_image
call docker pull "%MIRROR%" 1>&2
if not errorlevel 1 goto pull_tag
if "%DOCKER_TRANSPORT_SERVER_HOST%"=="" goto pull_pull_failed
call ssh "%DOCKER_TRANSPORT_SERVER_HOST%" "sh -l -c 'irelay push %IR_REF%'" 1>&2
call docker pull "%MIRROR%" 1>&2
if errorlevel 1 goto pull_pull_failed

:pull_tag
call docker tag "%MIRROR%" "%NAMETAG%" 1>&2
if errorlevel 1 goto pull_tag_failed
echo IMAGE=%IMG%
echo MIRROR=%MIRROR%
exit /b 0

:pull_pull_failed
1>&2 echo irelay: docker pull failed: %MIRROR%
exit /b 1

:pull_tag_failed
1>&2 echo irelay: docker tag failed: %MIRROR% -^> %NAMETAG%
exit /b 1

:usage
1>&2 echo irelay: usage: irelay push ^<REF^> ^| irelay pull ^<REF^>
exit /b 1

:check_done
if /i not "%META%"=="OK" exit /b 1
echo OK
exit /b 0

rem ---- config file resolution ---------------------------------------------
rem Precedence per setting: non-empty environment variable > config file >
rem default. An EMPTY environment value counts as unset. The config file is
rem PARSED line by line (never sourced). Path: IRELAY_CONFIG when non-empty,
rem else %APPDATA%\irelay\config. A missing file is not an error; a path that
rem exists and cannot be read (a directory) reports the frozen message.
:load_config
set "CFG_ERR="
set "CFG=%IRELAY_CONFIG%"
if not defined CFG set "CFG=%APPDATA%\irelay\config"
if not exist "%CFG%" goto :eof
if exist "%CFG%\" goto cfg_unreadable
for /f "usebackq tokens=1,* delims==" %%A in ("%CFG%") do (
    call :cfg_handle "%%A" "%%B"
)
goto :eof

:cfg_unreadable
setlocal EnableDelayedExpansion
1>&2 echo irelay: cannot read config: !CFG!
endlocal
set "CFG_ERR=1"
goto :eof

:cfg_handle
set "CK=%~1"
set "CV=%~2"
call :trim_ascii CK
call :trim_ascii CV
if /i "%CK%"=="DOCKER_MIRROR_REP" call :cfg_setifempty DOCKER_MIRROR_REP
if /i "%CK%"=="DOCKER_TRANSPORT_SERVER_HOST" call :cfg_setifempty DOCKER_TRANSPORT_SERVER_HOST
if /i "%CK%"=="DOCKER_MIRROR_TAG_INCLUDE_HOST" call :cfg_setifempty DOCKER_MIRROR_TAG_INCLUDE_HOST
if /i "%CK%"=="DOCKER_MIRROR_TAG_INCLUDE_DIGEST" call :cfg_setifempty DOCKER_MIRROR_TAG_INCLUDE_DIGEST
goto :eof

:cfg_setifempty
rem %1 = variable name, CV = desired value; only when the current value is empty
call set "CUR=%%%1%%"
if "%CUR%"=="" set "%1=%CV%"
goto :eof

:trim_ascii
rem trim ASCII spaces (0x20) from the variable whose name is in %1
call set "TV=%%%1%%"
:trim_ascii_l
if "%TV:~0,1%"==" " (
    set "TV=%TV:~1%"
    goto trim_ascii_l
)
:trim_ascii_r
if "%TV:~-1%"==" " (
    set "TV=%TV:~0,-1%"
    goto trim_ascii_r
)
set "%1=%TV%"
goto :eof

