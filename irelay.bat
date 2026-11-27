@echo off
rem irelay.bat -- single-file Docker image relay tool (Windows cmd).
rem
rem This is the Windows port of irelay.sh. This revision implements CLI
rem dispatch, the frozen validation order (argument/subcommand, HOST switch,
rem DIGEST switch, DOCKER_MIRROR_REP presence, DOCKER_MIRROR_REP syntax, REF
rem parse) and reference parsing with the SAME decisions and the SAME bytes of
rem output as irelay.sh. A valid reference exits 0 silently; every rejection
rem exits 1, writes zero bytes to stdout and the frozen message to stderr.
rem No docker call is made anywhere in this revision (the pipelines arrive in
rem later todos).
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
rem because cmd would expand it. Dispatch (below) stays in plain batch.
rem
rem CRITICAL PARITY NOTE: `Foo/bar:1` is LEGAL -- batch, like the shell
rem version, treats a non-all-lowercase first slash segment as the registry,
rem so `Foo/bar:1` means registry `foo` + image `bar:1`. Uppercase-path
rem rejection only applies to an explicit registry whose path is uppercase,
rem e.g. `registry.example.com/Foo/bar:1`.

setlocal DisableDelayedExpansion

rem ---- dispatch: push/pull only, exactly one REF ---------------------------
rem -h in the SUBCOMMAND position is a usage error; `push -h` reaches the
rem parser and becomes an invalid reference.
if "%~1"=="" goto usage
set "SUB=%~1"
shift
if "%SUB%"=="push" goto subok
if "%SUB%"=="pull" goto subok
goto usage

:subok
if "%~1"=="" goto usage
set "IR_REF=%~1"
shift
if not "%~1"=="" goto usage

rem ---- frozen validation order and reference parser -----------------------
powershell -NoProfile -Command "$ErrorActionPreference='Stop';function Fail([string]$m){[Console]::Error.WriteLine($m);exit 1};function FailRef([string]$v){Fail ('irelay: invalid reference: '+$v)};function FailRep([string]$v){Fail ('irelay: invalid DOCKER_MIRROR_REP: '+$v)};function LowerAscii([string]$s){$b=New-Object System.Text.StringBuilder;foreach($ch in $s.ToCharArray()){$c=[int]$ch;if($c -ge 65 -and $c -le 90){[void]$b.Append([char]($c+32))}else{[void]$b.Append($ch)}};return $b.ToString()};function EscCanon([string]$s){$b=New-Object System.Text.StringBuilder;foreach($ch in $s.ToCharArray()){$q=[string]$ch;if($q -ceq '_'){[void]$b.Append('__')}elseif($q -ceq '/'){[void]$b.Append('_s')}elseif($q -ceq ':'){[void]$b.Append('_c')}elseif($q -ceq '['){[void]$b.Append('_b')}elseif($q -ceq ']'){[void]$b.Append('_e')}elseif($q -ceq '@'){[void]$b.Append('_a')}else{[void]$b.Append($ch)}};return $b.ToString()};function ValidHost([string]$h){if([string]::IsNullOrEmpty($h)){return $false};if($h.StartsWith('.') -or $h.EndsWith('.')){return $false};foreach($l in $h.Split('.')){if($l -eq ''){return $false};if($l -notmatch '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$'){return $false}};return $true};function ValidDomain([string]$d){if([string]::IsNullOrEmpty($d)){return $false};if($d.StartsWith('[')){$cl=$d.IndexOf(']');if($cl -lt 0){return $false};$ins=$d.Substring(1,$cl-1);$aft=$d.Substring($cl+1);if($ins -eq ''){return $false};if($ins -notmatch '^[0-9A-Fa-f:]+$'){return $false};if(-not $ins.Contains(':')){return $false};if($aft -eq ''){return $true};if($aft.StartsWith(':')){$p=$aft.Substring(1);if($p -eq '' -or $p -notmatch '^[0-9]+$'){return $false};return $true};return $false};if($d.Contains(':')){$lc=$d.LastIndexOf(':');$h=$d.Substring(0,$lc);$p=$d.Substring($lc+1);if($h -eq '' -or $h.Contains(':')){return $false};if($p -eq '' -or $p -notmatch '^[0-9]+$'){return $false};return (ValidHost $h)};return (ValidHost $d)};function ValidComponent([string]$c){if([string]::IsNullOrEmpty($c)){return $false};if($c -cnotmatch '^[a-z0-9._-]+$'){return $false};if($c -cmatch '^[._-]' -or $c -cmatch '[._-]$'){return $false};$i=0;while($i -lt $c.Length){if($c[$i] -cnotmatch '[a-z0-9]'){return $false};while($i -lt $c.Length -and $c[$i] -cmatch '[a-z0-9]'){$i++};if($i -ge $c.Length){break};if($c[$i] -eq '.'){$i++}elseif($c[$i] -eq '_'){$i++;if($i -lt $c.Length -and $c[$i] -eq '_'){$i++}}elseif($c[$i] -eq '-'){while($i -lt $c.Length -and $c[$i] -eq '-'){$i++}}else{return $false};if($i -ge $c.Length){return $false};if($c[$i] -cnotmatch '[a-z0-9]'){return $false}};return $true};$r=$env:IR_REF;if($null -eq $r){$r=''};$hs=$env:DOCKER_MIRROR_TAG_INCLUDE_HOST;if([string]::IsNullOrEmpty($hs)){$hs='0'};if($hs -ne '0' -and $hs -ne '1'){Fail ('irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_HOST: '+$hs)};$dg=$env:DOCKER_MIRROR_TAG_INCLUDE_DIGEST;if([string]::IsNullOrEmpty($dg)){$dg='0'};if($dg -ne '0' -and $dg -ne '1'){Fail ('irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_DIGEST: '+$dg)};$rep=$env:DOCKER_MIRROR_REP;if([string]::IsNullOrEmpty($rep)){Fail 'irelay: DOCKER_MIRROR_REP is required'};if($rep.Contains('@')){FailRep $rep};$sl=$rep.IndexOf('/');if($sl -lt 0){FailRep $rep};$rf=$rep.Substring(0,$sl);$rr=$rep.Substring($sl+1);if(-not ($rf.Contains('.') -or $rf.Contains(':') -or $rf -ceq 'localhost')){FailRep $rep};$rl=$rr.Substring($rr.LastIndexOf('/')+1);if($rl.Contains(':')){FailRep $rep};if(-not $rr.Contains('/')){FailRep $rep};$reg=LowerAscii $rf;if(-not (ValidDomain $reg)){FailRep $rep};if($rr -cmatch '[A-Z]'){FailRep $rep};foreach($cmp in $rr.Split('/')){if(-not (ValidComponent $cmp)){FailRep $rep}};if(($reg.Length+1+$rr.Length) -gt 255){FailRep $rep};if($r.StartsWith('-')){FailRef $r};if($r -eq ''){FailRef $r};if($r -cmatch '^[a-f0-9]{64}$'){FailRef $r};$nd=$false;$hex='';$at=$r.IndexOf('@');if($at -ge 0){$nt=$r.Substring(0,$at);$dd=$r.Substring($at+1);if($dd.Contains('@')){FailRef $r};if(-not $dd.StartsWith('sha256:')){FailRef $r};$hex=$dd.Substring(7);if($hex.Length -ne 64){FailRef $r};if($hex -cnotmatch '^[0-9A-Fa-f]+$'){FailRef $r};$hex=LowerAscii $hex;$nd=$true}else{$nt=$r};$ls=$nt.LastIndexOf('/');if($ls -ge 0){$lseg=$nt.Substring($ls+1)}else{$lseg=$nt};$ci=$lseg.LastIndexOf(':');if($ci -ge 0){$tag=$lseg.Substring($ci+1);if($tag -eq ''){FailRef $r};if($ls -ge 0){$nm=$nt.Substring(0,$ls+1+$ci)}else{$nm=$nt.Substring(0,$ci)}}else{$nm=$nt;$tag='latest'};$sl2=$nm.IndexOf('/');if($sl2 -ge 0){$fe=$nm.Substring(0,$sl2);$rp=$nm.Substring($sl2+1);$isdom=($fe.Contains('.') -or $fe.Contains(':') -or ($fe -ceq 'localhost'));if(-not $isdom){if((LowerAscii $fe) -cne $fe){$isdom=$true}};if($isdom){$dom=$fe;$path=$rp}else{$dom='docker.io';$path=$nm}}else{$dom='docker.io';$path=$nm};$dom=LowerAscii $dom;if($dom -ceq 'index.docker.io'){$dom='docker.io'};if(-not (ValidDomain $dom)){FailRef $r};if($dom -ceq 'docker.io'){if(-not $path.Contains('/')){if($path -ne ''){$path='library/'+$path}}};if($path -eq ''){FailRef $r};if($path -cmatch '[A-Z]'){FailRef $r};if($path.StartsWith('/') -or $path.EndsWith('/') -or $path.Contains('//')){FailRef $r};foreach($cmp in $path.Split('/')){if(-not (ValidComponent $cmp)){FailRef $r}};if(($dom.Length+1+$path.Length) -gt 255){FailRef $r};if($tag.Length -gt 128){FailRef $r};if($tag -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'){FailRef $r};$cb='';if($hs -eq '1'){$cb=$dom+'/'+$path+':'+$tag}else{$cb=$path+':'+$tag};if($nd -and ($dg -eq '1')){$cb=$cb+'@sha256:'+$hex};$ce=EscCanon $cb;$cl=$ce.Length;if($cl -gt 128){if((-not $nd) -or ($dg -ne '1')){Fail ('irelay: mirror tag too long: '+$cl+' '+[char]62+' 128')};$ndel=$cl-128;if((64-$ndel) -lt 12){Fail ('irelay: mirror tag too long: '+$cl+' '+[char]62+' 128')}};exit 0"
exit /b %ERRORLEVEL%

:usage
1>&2 echo irelay: usage: irelay push ^<REF^> ^| irelay pull ^<REF^>
exit /b 1
