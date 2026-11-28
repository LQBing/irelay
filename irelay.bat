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
set "IR_SELF=%~f0"

rem ---- dispatch: push/pull (exactly one REF) or --check (no REF) -----------
rem -h in the SUBCOMMAND position is a usage error; `push -h` reaches the
rem parser and becomes an invalid reference.
if "%~1"=="" goto usage
set "SUB=%~1"
shift
if "%SUB%"=="push" goto subok
if "%SUB%"=="pull" goto subok
if "%SUB%"=="--check" goto checkok
if "%SUB%"=="config" goto cfg_dispatch
goto usage

rem ---- config: delegated to one embedded PowerShell script -----------------
rem The config family (show/path/get/init/set/unset) is implemented in the
rem PowerShell block at the end of this file (between the IR_CFG_PS markers).
rem This dispatch only collects the arguments into the inherited environment
rem and starts one PowerShell process; stdout is never captured, so the
rem multi-line `config` report reaches the caller unchanged. IR_SELF lets the
rem embedded script locate this file and re-run itself with --check on a
rem candidate config (validation is not duplicated).
:cfg_dispatch
rem The original command line is passed verbatim and re-tokenized in
rem PowerShell. cmd splits batch positional parameters (%1..%9) at '=' as
rem well as at spaces/tabs, so `config set KEY=VALUE` arrives as two
rem positional arguments; the raw line keeps the '=' intact so the pair can
rem be recovered exactly. Tokenizing here (spaces/tabs only, double quotes
rem grouped) gives the same argv as the sh implementation sees.
set "IR_CFG_CMDLINE=%*"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$l=Get-Content -LiteralPath $env:IR_SELF; $b=-1;$e=-1; for($i=0;$i -lt $l.Length;$i++){ if($l[$i] -ceq 'rem IR_CFG_PS_BEGIN'){$b=$i}; if($l[$i] -ceq 'rem IR_CFG_PS_END'){$e=$i;break} }; if($b -lt 0 -or $e -lt 0){[Console]::Error.WriteLine('irelay: internal error: config script not found');exit 2}; $s=($l[($b+1)..($e-1)]) -join [char]10; Invoke-Expression $s"
exit /b %ERRORLEVEL%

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
1>&2 echo irelay: usage: irelay push ^<REF^> ^| irelay pull ^<REF^> ^| irelay --check ^| irelay config ^<show^|showall^|path^|get^|init^|set^|unset^>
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
rem Record which variables were supplied by a NON-EMPTY environment value
rem before parsing. Config lines overwrite unconditionally (last-wins, like
rem irelay.sh) except for those variables; an empty environment value counts
rem as unset and therefore falls through to the file.
set "ENV_REP="
if not "%DOCKER_MIRROR_REP%"=="" set "ENV_REP=1"
set "ENV_HOST="
if not "%DOCKER_TRANSPORT_SERVER_HOST%"=="" set "ENV_HOST=1"
set "ENV_HSH="
if not "%DOCKER_MIRROR_TAG_INCLUDE_HOST%"=="" set "ENV_HSH=1"
set "ENV_HDG="
if not "%DOCKER_MIRROR_TAG_INCLUDE_DIGEST%"=="" set "ENV_HDG=1"
if not exist "%CFG%" goto :eof
if exist "%CFG%\" goto cfg_unreadable
type "%CFG%" >nul 2>&1 || goto cfg_unreadable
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
if /i "%CK%"=="DOCKER_MIRROR_REP" if not defined ENV_REP set "DOCKER_MIRROR_REP=%CV%"
if /i "%CK%"=="DOCKER_TRANSPORT_SERVER_HOST" if not defined ENV_HOST set "DOCKER_TRANSPORT_SERVER_HOST=%CV%"
if /i "%CK%"=="DOCKER_MIRROR_TAG_INCLUDE_HOST" if not defined ENV_HSH set "DOCKER_MIRROR_TAG_INCLUDE_HOST=%CV%"
if /i "%CK%"=="DOCKER_MIRROR_TAG_INCLUDE_DIGEST" if not defined ENV_HDG set "DOCKER_MIRROR_TAG_INCLUDE_DIGEST=%CV%"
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


exit /b 0

rem IR_CFG_PS_BEGIN
$ErrorActionPreference = 'Stop'
function FailMsg([string]$m) { [Console]::Error.WriteLine($m); exit 1 }
function FailUsage { FailMsg 'irelay: usage: irelay push <REF> | irelay pull <REF> | irelay --check | irelay config <show|showall|path|get|init|set|unset>' }
$Keys = @('DOCKER_MIRROR_REP', 'DOCKER_TRANSPORT_SERVER_HOST', 'DOCKER_MIRROR_TAG_INCLUDE_HOST', 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST')
function Known([string]$k) { foreach ($x in $Keys) { if ($k -ieq $x) { return $true } }; return $false }
function ResolveCfg {
    $p = [Environment]::GetEnvironmentVariable('IRELAY_CONFIG')
    if (-not [string]::IsNullOrEmpty($p)) { return $p }
    return (Join-Path ([Environment]::GetEnvironmentVariable('APPDATA')) 'irelay\config')
}
function ReadCfg([string]$path) {
    $h = @{}
    if (-not (Test-Path -LiteralPath $path)) { return $h }
    if (Test-Path -LiteralPath $path -PathType Container) { FailMsg ('irelay: cannot read config: ' + $path) }
    try { $lines = [System.IO.File]::ReadAllLines($path) } catch { FailMsg ('irelay: cannot read config: ' + $path) }
    foreach ($line in $lines) {
        $l = $line
        if ($l.EndsWith([string][char]13)) { $l = $l.Substring(0, $l.Length - 1) }
        $t = $l.Trim([char]32)
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        $eq = $t.IndexOf('=')
        if ($eq -lt 0) { continue }
        $k = $t.Substring(0, $eq).Trim([char]32)
        $v = $t.Substring($eq + 1).Trim([char]32)
        if (Known $k) { $h[$k] = $v }
    }
    return $h
}
function Eff([string]$name, $cfg) {
    $e = [Environment]::GetEnvironmentVariable($name)
    if (-not [string]::IsNullOrEmpty($e)) { return @($e, 'env') }
    $c = $cfg[$name]
    if (-not [string]::IsNullOrEmpty($c)) { return @($c, 'config') }
    return @('', 'default')
}
function Show {
    $p = ResolveCfg
    $c = ReadCfg $p
    $x = Eff 'DOCKER_MIRROR_REP' $c
    $v = $x[0]; if ([string]::IsNullOrEmpty($v)) { $v = '(unset)' }
    [Console]::Out.WriteLine('DOCKER_MIRROR_REP=' + $v + ' (' + $x[1] + ')')
    $x = Eff 'DOCKER_TRANSPORT_SERVER_HOST' $c
    $v = $x[0]; if ([string]::IsNullOrEmpty($v)) { $v = '(empty)' }
    [Console]::Out.WriteLine('DOCKER_TRANSPORT_SERVER_HOST=' + $v + ' (' + $x[1] + ')')
    $x = Eff 'DOCKER_MIRROR_TAG_INCLUDE_HOST' $c
    $v = $x[0]; if ([string]::IsNullOrEmpty($v)) { $v = '0' }
    [Console]::Out.WriteLine('DOCKER_MIRROR_TAG_INCLUDE_HOST=' + $v + ' (' + $x[1] + ')')
    $x = Eff 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST' $c
    $v = $x[0]; if ([string]::IsNullOrEmpty($v)) { $v = '0' }
    [Console]::Out.WriteLine('DOCKER_MIRROR_TAG_INCLUDE_DIGEST=' + $v + ' (' + $x[1] + ')')
}
function ShowBlock([string]$name, $cfg, [string]$defdisp, [string]$emptyeff) {
    $e = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrEmpty($e)) { $e = '(unset)' }
    $cd = $cfg[$name]
    if ([string]::IsNullOrEmpty($cd)) { $cd = '(unset)' }
    $x = Eff $name $cfg
    $ev = $x[0]
    if ([string]::IsNullOrEmpty($ev)) { $ev = $emptyeff }
    $nl = NewLine2
    $s = $name + $nl
    $s = $s + ('  ' + 'env'.PadRight(9) + ' = ' + $e + $nl)
    $s = $s + ('  ' + 'config'.PadRight(9) + ' = ' + $cd + $nl)
    $s = $s + ('  ' + 'default'.PadRight(9) + ' = ' + $defdisp + $nl)
    $s = $s + ('  ' + 'effective'.PadRight(9) + ' = ' + $ev + ' (' + $x[1] + ')' + $nl)
    return $s
}
function ShowAll {
    $p = ResolveCfg
    $c = ReadCfg $p
    $state = 'missing'
    if (Test-Path -LiteralPath $p) { $state = 'present' }
    $nl = NewLine2
    $s = 'CONFIG_FILE=' + $p + ' (' + $state + ')' + $nl + $nl
    $s = $s + (ShowBlock 'DOCKER_MIRROR_REP' $c '(unset)' '(unset)') + $nl
    $s = $s + (ShowBlock 'DOCKER_TRANSPORT_SERVER_HOST' $c '(empty)' '(empty)') + $nl
    $s = $s + (ShowBlock 'DOCKER_MIRROR_TAG_INCLUDE_HOST' $c '0' '0') + $nl
    $s = $s + (ShowBlock 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST' $c '0' '0')
    [Console]::Out.Write($s)
}
function ReadSwitchPrompt([string]$name, [string]$def) {
    $show = $def
    if ([string]::IsNullOrEmpty($show)) { $show = '0' }
    while ($true) {
        $ans = Read-Host ($name + ' [' + $show + ']')
        if ([string]::IsNullOrEmpty($ans)) { return $def }
        if (($ans -ceq '0') -or ($ans -ceq '1')) { return $ans }
        [Console]::Error.WriteLine('must be 0 or 1')
    }
}
function GetOne([string]$key) {
    if (-not (Known $key)) { FailMsg ('irelay: unknown config key: ' + $key) }
    $key = $key.ToUpperInvariant()
    $c = ReadCfg (ResolveCfg)
    $x = Eff $key $c
    if (-not [string]::IsNullOrEmpty($x[0])) { [Console]::Out.WriteLine($x[0]) }
}
function GetPath { [Console]::Out.WriteLine((ResolveCfg)) }
function NewLine2 { return ([string][char]13 + [string][char]10) }
function WriteText([string]$path, [string]$text) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, $text, $enc)
}
function Protect([string]$path) {
    $acl = Get-Acl -LiteralPath $path
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) { [void]$acl.RemoveAccessRule($rule) }
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $newRule = New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', 'Allow')
    [void]$acl.AddAccessRule($newRule)
    Set-Acl -LiteralPath $path -AclObject $acl
}
function ValidateCfg([string]$tmp) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = [Environment]::GetEnvironmentVariable('ComSpec')
    $psi.Arguments = '/c ""' + [Environment]::GetEnvironmentVariable('IR_SELF') + '" --check"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $envs = $psi.EnvironmentVariables
    $envs['IRELAY_CONFIG'] = $tmp
    foreach ($k in $Keys) { [void]$envs.Remove($k) }
    $proc = [System.Diagnostics.Process]::Start($psi)
    $null = $proc.StandardOutput.ReadToEnd()
    $err = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) { [Console]::Error.Write($err); return $false }
    return $true
}
function TempPath([string]$path) {
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) {
        try { New-Item -ItemType Directory -Force -Path $dir | Out-Null } catch { FailMsg ('irelay: cannot write config: ' + $path) }
    }
    return (Join-Path $dir ('.irelay-config-' + [guid]::NewGuid().ToString('N') + '.tmp'))
}
function WriteTmp([string]$path, [string]$text, [string]$cfg) {
    try { WriteText $path $text } catch {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        FailMsg ('irelay: cannot write config: ' + $cfg)
    }
}
function CommitTemp([string]$tmp, [string]$cfg) {
    try {
        Protect $tmp
        Move-Item -LiteralPath $tmp -Destination $cfg -Force
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        FailMsg ('irelay: cannot write config: ' + $cfg)
    }
}
function Init([object[]]$a) {
    $force = $false; $yes = $false
    $rep = $null; $hostv = $null; $hsh = $null; $hdg = $null
    $i = 0
    while ($i -lt $a.Length) {
        $arg = [string]$a[$i]
        if ($arg -eq '--force') { $force = $true; $i++; continue }
        if ($arg -eq '--yes' -or $arg -eq '-y') { $yes = $true; $i++; continue }
        if ($arg.StartsWith('--rep=')) { $rep = $arg.Substring(6); $i++; continue }
        if ($arg -eq '--rep') { if ($i + 1 -ge $a.Length) { FailUsage }; $rep = [string]$a[$i + 1]; $i += 2; continue }
        if ($arg.StartsWith('--host=')) { $hostv = $arg.Substring(7); $i++; continue }
        if ($arg -eq '--host') { if ($i + 1 -ge $a.Length) { FailUsage }; $hostv = [string]$a[$i + 1]; $i += 2; continue }
        if ($arg.StartsWith('--switch-host=')) { $hsh = $arg.Substring(14); $i++; continue }
        if ($arg -eq '--switch-host') { if ($i + 1 -ge $a.Length) { FailUsage }; $hsh = [string]$a[$i + 1]; $i += 2; continue }
        if ($arg.StartsWith('--switch-digest=')) { $hdg = $arg.Substring(16); $i++; continue }
        if ($arg -eq '--switch-digest') { if ($i + 1 -ge $a.Length) { FailUsage }; $hdg = [string]$a[$i + 1]; $i += 2; continue }
        FailUsage
    }
    $cfg = ResolveCfg
    $exists = Test-Path -LiteralPath $cfg
    if ($exists -and (-not $force)) { FailMsg ('irelay: config already exists: ' + $cfg) }

    $existing = @{}
    if ($exists) { $existing = ReadCfg $cfg }

    $defRep = [Environment]::GetEnvironmentVariable('DOCKER_MIRROR_REP')
    if ([string]::IsNullOrEmpty($defRep)) { $defRep = $existing['DOCKER_MIRROR_REP'] }
    if ($null -eq $defRep) { $defRep = '' }
    $defHost = [Environment]::GetEnvironmentVariable('DOCKER_TRANSPORT_SERVER_HOST')
    if ([string]::IsNullOrEmpty($defHost)) { $defHost = $existing['DOCKER_TRANSPORT_SERVER_HOST'] }
    if ($null -eq $defHost) { $defHost = '' }
    $defHsh = [Environment]::GetEnvironmentVariable('DOCKER_MIRROR_TAG_INCLUDE_HOST')
    if ([string]::IsNullOrEmpty($defHsh)) { $defHsh = $existing['DOCKER_MIRROR_TAG_INCLUDE_HOST'] }
    if ([string]::IsNullOrEmpty($defHsh)) { $defHsh = '0' }
    $defHdg = [Environment]::GetEnvironmentVariable('DOCKER_MIRROR_TAG_INCLUDE_DIGEST')
    if ([string]::IsNullOrEmpty($defHdg)) { $defHdg = $existing['DOCKER_MIRROR_TAG_INCLUDE_DIGEST'] }
    if ([string]::IsNullOrEmpty($defHdg)) { $defHdg = '0' }

    $inter = (-not [Console]::IsInputRedirected) -and (-not $yes)

    if ($null -ne $rep) {
        $repVal = $rep
    } elseif ($inter) {
        while ($true) {
            $show = $defRep
            if ([string]::IsNullOrEmpty($show)) { $show = 'unset' }
            $ans = Read-Host ('DOCKER_MIRROR_REP [' + $show + ']')
            if ([string]::IsNullOrEmpty($ans)) { $repVal = $defRep } else { $repVal = $ans }
            if (-not [string]::IsNullOrEmpty($repVal)) { break }
            [Console]::Error.WriteLine('DOCKER_MIRROR_REP must not be empty, please retry.')
        }
    } else {
        $repVal = $defRep
        if ([string]::IsNullOrEmpty($repVal)) { FailMsg 'irelay: DOCKER_MIRROR_REP is required' }
    }

    if ($null -ne $hostv) {
        $hostVal = $hostv
    } elseif ($inter) {
        $show = $defHost
        if ([string]::IsNullOrEmpty($show)) { $show = 'empty' }
        $ans = Read-Host ('DOCKER_TRANSPORT_SERVER_HOST [' + $show + ']')
        if ([string]::IsNullOrEmpty($ans)) { $hostVal = $defHost } else { $hostVal = $ans }
    } else {
        $hostVal = $defHost
    }

    if ($null -ne $hsh) {
        $hshVal = $hsh
    } elseif ($inter) {
        $hshVal = ReadSwitchPrompt 'DOCKER_MIRROR_TAG_INCLUDE_HOST' $defHsh
    } else {
        $hshVal = $defHsh
    }

    if ($null -ne $hdg) {
        $hdgVal = $hdg
    } elseif ($inter) {
        $hdgVal = ReadSwitchPrompt 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST' $defHdg
    } else {
        $hdgVal = $defHdg
    }

    $nl = NewLine2
    $text = 'DOCKER_MIRROR_REP=' + $repVal + $nl + 'DOCKER_TRANSPORT_SERVER_HOST=' + $hostVal + $nl + 'DOCKER_MIRROR_TAG_INCLUDE_HOST=' + $hshVal + $nl + 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST=' + $hdgVal + $nl
    $tmp = TempPath $cfg
    WriteTmp $tmp $text $cfg
    if (-not (ValidateCfg $tmp)) { Remove-Item -LiteralPath $tmp -Force; exit 1 }
    CommitTemp $tmp $cfg
}
function Transform([string]$key, [string]$val, [string[]]$lines) {
    $out = New-Object System.Collections.ArrayList
    $done = $false
    foreach ($line in $lines) {
        $l = $line
        if ($l.EndsWith([string][char]13)) { $l = $l.Substring(0, $l.Length - 1) }
        $t = $l.Trim([char]32)
        $hit = $false
        if ($t -ne '' -and -not $t.StartsWith('#')) {
            $eq = $t.IndexOf('=')
            if ($eq -ge 0) {
                $k = $t.Substring(0, $eq).Trim([char]32)
                if ($k -ieq $key) { $hit = $true }
            }
        }
        if ($hit) {
            if ((-not $done) -and ($val -ne '')) { [void]$out.Add($key + '=' + $val) }
            $done = $true
            continue
        }
        [void]$out.Add($l)
    }
    if ((-not $done) -and ($val -ne '')) { [void]$out.Add($key + '=' + $val) }
    return $out
}
function SetOne([string]$pair) {
    $eq = $pair.IndexOf('=')
    if ($eq -lt 0) { FailUsage }
    $key = $pair.Substring(0, $eq)
    $val = $pair.Substring($eq + 1)
    if (-not (Known $key)) { FailMsg ('irelay: unknown config key: ' + $key) }
    $key = $key.ToUpperInvariant()
    $cfg = ResolveCfg
    $exists = Test-Path -LiteralPath $cfg
    if ($exists -and (Test-Path -LiteralPath $cfg -PathType Container)) { FailMsg ('irelay: cannot read config: ' + $cfg) }
    if ((-not $exists) -and ($val -eq '')) { return }
    $lines = @()
    if ($exists) {
        try { $lines = [System.IO.File]::ReadAllLines($cfg) } catch { FailMsg ('irelay: cannot read config: ' + $cfg) }
    }
    $out = Transform $key $val $lines
    $nl = NewLine2
    $text = ''
    foreach ($line in $out) { $text = $text + $line + $nl }
    $tmp = TempPath $cfg
    WriteTmp $tmp $text $cfg
    if ($val -ne '') {
        if (-not (ValidateCfg $tmp)) { Remove-Item -LiteralPath $tmp -Force; exit 1 }
    }
    CommitTemp $tmp $cfg
}
function UnsetOne([string]$key) { SetOne ($key + '=') }
# SplitArgs re-tokenizes the original command line exactly like the sh leg:
# spaces and tabs separate arguments, double quotes group, and a quoted empty
# string yields an empty argument (never silently dropped).
function SplitArgs([string]$line) {
    $tokens = New-Object System.Collections.ArrayList
    $cur = New-Object System.Text.StringBuilder
    $inq = $false
    $has = $false
    foreach ($ch in $line.ToCharArray()) {
        if ($ch -ceq [char]34) { $inq = -not $inq; $has = $true; continue }
        if ((-not $inq) -and (($ch -ceq [char]32) -or ($ch -ceq [char]9))) {
            if ($has -or ($cur.Length -gt 0)) { [void]$tokens.Add($cur.ToString()); [void]$cur.Clear(); $has = $false }
            continue
        }
        [void]$cur.Append($ch); $has = $true
    }
    if ($has -or ($cur.Length -gt 0)) { [void]$tokens.Add($cur.ToString()) }
    return ,$tokens.ToArray()
}
$argv = SplitArgs ([Environment]::GetEnvironmentVariable('IR_CFG_CMDLINE'))
if ($argv.Length -lt 1) { FailUsage }
if ([string]$argv[0] -cne 'config') { FailUsage }
if ($argv.Length -eq 1) { Show; exit 0 }
$act = [string]$argv[1]
$rest = @()
if ($argv.Length -gt 2) { $rest = @($argv[2..($argv.Length - 1)]) }
if ($act -eq 'show') { if ($rest.Length -ne 0) { FailUsage }; Show; exit 0 }
if ($act -eq 'showall') { if ($rest.Length -ne 0) { FailUsage }; ShowAll; exit 0 }
if ($act -eq 'path') { if ($rest.Length -ne 0) { FailUsage }; GetPath; exit 0 }
if ($act -eq 'get') { if ($rest.Length -ne 1) { FailUsage }; GetOne ([string]$rest[0]); exit 0 }
if ($act -eq 'init') { Init $rest; exit 0 }
if ($act -eq 'set') { if ($rest.Length -ne 1) { FailUsage }; SetOne ([string]$rest[0]); exit 0 }
if ($act -eq 'unset') { if ($rest.Length -ne 1) { FailUsage }; UnsetOne ([string]$rest[0]); exit 0 }
FailUsage
rem IR_CFG_PS_END
