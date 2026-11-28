# tests/config-write.ps1 -- write-path tests for `irelay.bat config init/set/unset`.
#
# Isolated APPDATA and IRELAY_CONFIG; no network, no docker. The installer does
# not need to be present and -FromFile is not involved. Run with:
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests/config-write.ps1
#
# Every assertion prints PASS or FAIL; the script exits 1 if any assertion
# failed, 0 otherwise.

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Bat = Join-Path $Root 'irelay.bat'
$Work = Join-Path ([System.IO.Path]::GetTempPath()) ('irelay-cfg-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $Work | Out-Null

$Usage = 'irelay: usage: irelay push <REF> | irelay pull <REF> | irelay --check | irelay config <show|showall|path|get|init|set|unset>'
$SavedAppData = $env:APPDATA
$SavedConfig = $env:IRELAY_CONFIG
$SavedDocker = @{}
foreach ($k in @('DOCKER_MIRROR_REP', 'DOCKER_TRANSPORT_SERVER_HOST', 'DOCKER_MIRROR_TAG_INCLUDE_HOST', 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST')) {
    $SavedDocker[$k] = [Environment]::GetEnvironmentVariable($k)
    [Environment]::SetEnvironmentVariable($k, $null)
}

$Pass = 0
$Fail = 0
function Ok([string]$m) { $script:Pass++; Write-Host ("PASS " + $m) }
function Bad([string]$m, [string]$d) { $script:Fail++; Write-Host ("FAIL " + $m); if ($d) { Write-Host ("     " + $d) } }
function AssertEq([string]$m, $a, $b) {
    if ([string]$a -ceq [string]$b) { Ok $m } else { Bad $m ("expected [" + $b + "] got [" + $a + "]") }
}
function AssertTrue([string]$m, [bool]$c, [string]$d) {
    if ($c) { Ok $m } else { Bad $m $d }
}
function RunCapture([string[]]$argv) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $line = '/c ""' + $Bat + '"'
    foreach ($a in $argv) { if ($a -eq '') { $line += ' ""' } else { $line += ' ' + $a } }
    $line += '"'
    $psi.Arguments = $line
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $o = $proc.StandardOutput.ReadToEnd()
    $e = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ Exit = $proc.ExitCode; Out = $o; Err = $e }
}
function FileHash([string]$p) { return (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash }
function ReadText([string]$p) { return [System.IO.File]::ReadAllText($p, (New-Object System.Text.UTF8Encoding($false))) }
function WriteConfigText([string]$p, [string]$text) {
    $dir = Split-Path -Parent $p
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($p, $text, $enc)
}
function AssertNoLeftovers([string]$label) {
    $left = @(Get-ChildItem -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*.tmp*' -or $_.Name -like '.irelay-config*' })
    AssertEq $label $left.Count 0
}

$NL = [string][char]13 + [string][char]10
$Cfg = Join-Path $Work 'appdata\irelay\config'
$env:APPDATA = Join-Path $Work 'appdata'
$env:IRELAY_CONFIG = $null

try {
    # ---- 1. init creates four CRLF lines, no BOM, owner-only ACL, --check OK
    $r = RunCapture @('config', 'init', '--yes', '--rep=registry.example.com/ns/img', '--host=root@relay.example', '--switch-host=1', '--switch-digest=1')
    AssertEq 'init exit 0' $r.Exit 0
    AssertTrue 'init creates the config' (Test-Path -LiteralPath $Cfg) $Cfg
    $bytes = [System.IO.File]::ReadAllBytes($Cfg)
    AssertTrue 'init writes no BOM' (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) 'BOM found'
    $nlOk = $true
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        if ($bytes[$i] -eq 0x0A) { if ($i -eq 0 -or $bytes[$i - 1] -ne 0x0D) { $nlOk = $false } }
    }
    AssertTrue 'init writes CRLF only' $nlOk 'lone LF found'
    $text = ReadText $Cfg
    $expected = 'DOCKER_MIRROR_REP=registry.example.com/ns/img' + $NL + 'DOCKER_TRANSPORT_SERVER_HOST=root@relay.example' + $NL + 'DOCKER_MIRROR_TAG_INCLUDE_HOST=1' + $NL + 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST=1' + $NL
    AssertEq 'init content is canonical' $text $expected
    $parts = $text -split [regex]::Escape($NL)
    AssertEq 'init writes exactly four lines' $parts.Count 5
    $acl = Get-Acl -LiteralPath $Cfg
    AssertTrue 'init ACL is protected (no inheritance)' $acl.AreAccessRulesProtected 'AreAccessRulesProtected is false'
    AssertEq 'init ACL has one rule' $acl.Access.Count 1
    AssertEq 'init ACL is the current user' $acl.Access[0].IdentityReference.Value ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    $check = RunCapture @('--check')
    AssertEq 'init candidate passes --check' $check.Exit 0
    AssertEq 'init --check stdout' $check.Out "OK`r`n"
    AssertEq 'init --check stderr empty' $check.Err ''

    # ---- 2. second init without --force fails and leaves the file untouched
    $before = FileHash $Cfg
    $r = RunCapture @('config', 'init', '--yes', '--rep=registry.example.com/alt/img')
    AssertEq 'second init exit 1' $r.Exit 1
    AssertEq 'second init frozen message' $r.Err ("irelay: config already exists: " + $Cfg + $NL)
    AssertEq 'second init leaves the file untouched' (FileHash $Cfg) $before

    # ---- 3. init --force rewrites
    $r = RunCapture @('config', 'init', '--yes', '--force', '--rep=registry.example.com/alt/img')
    AssertEq 'init --force exit 0' $r.Exit 0
    $forced = ReadText $Cfg
    AssertTrue 'init --force replaces REP' $forced.Contains('DOCKER_MIRROR_REP=registry.example.com/alt/img' + $NL) $forced
    AssertTrue 'init --force inherits HOST from the existing config' $forced.Contains('DOCKER_TRANSPORT_SERVER_HOST=root@relay.example' + $NL) $forced

    # ---- 4. invalid REP fails without creating or modifying the file
    $Fresh = Join-Path $Work 'fresh\config'
    $env:IRELAY_CONFIG = $Fresh
    $r = RunCapture @('config', 'init', '--yes', '--rep=bad')
    AssertEq 'invalid REP exit 1' $r.Exit 1
    AssertEq 'invalid REP frozen message' $r.Err ("irelay: invalid DOCKER_MIRROR_REP: bad" + $NL)
    AssertTrue 'invalid REP does not create the file' (-not (Test-Path -LiteralPath $Fresh)) $Fresh
    $env:IRELAY_CONFIG = $null
    $before = FileHash $Cfg
    $r = RunCapture @('config', 'init', '--yes', '--force', '--rep=bad')
    AssertEq 'invalid REP with --force exit 1' $r.Exit 1
    AssertEq 'invalid REP with --force does not modify' (FileHash $Cfg) $before

    # ---- 5. no temp files left behind
    AssertNoLeftovers 'no temp files left behind'

    # ---- 6. set preserves comments/unknown lines and collapses duplicates
    $dup = '# leading comment' + $NL + 'UNKNOWN_KEY=keep-me' + $NL + 'DOCKER_MIRROR_REP=registry.example.com/ns/img' + $NL + 'DOCKER_MIRROR_TAG_INCLUDE_HOST=0' + $NL + 'DOCKER_MIRROR_TAG_INCLUDE_HOST=1' + $NL + 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST=0' + $NL
    WriteConfigText $Cfg $dup
    $r = RunCapture @('config', 'get', 'DOCKER_MIRROR_TAG_INCLUDE_HOST')
    AssertEq 'duplicate keys: last value wins when read' $r.Out ("1" + $NL)
    $r = RunCapture @('config', 'set', 'DOCKER_MIRROR_TAG_INCLUDE_HOST=0')
    AssertEq 'set exit 0' $r.Exit 0
    $after = ReadText $Cfg
    AssertTrue 'set preserves the leading comment' $after.StartsWith('# leading comment' + $NL) $after
    AssertTrue 'set preserves the unknown line' $after.Contains('UNKNOWN_KEY=keep-me' + $NL) $after
    AssertEq 'duplicate keys collapse to one line' ([regex]::Matches($after, '(?m)^DOCKER_MIRROR_TAG_INCLUDE_HOST=')).Count 1
    AssertTrue 'set writes the requested value' $after.Contains('DOCKER_MIRROR_TAG_INCLUDE_HOST=0' + $NL) $after
    $check = RunCapture @('--check')
    AssertEq 'set candidate passes --check' $check.Exit 0

    # ---- 7. set KEY= removes the key without validation
    $r = RunCapture @('config', 'set', 'DOCKER_MIRROR_TAG_INCLUDE_HOST=')
    AssertEq 'set KEY= exit 0' $r.Exit 0
    $after = ReadText $Cfg
    AssertEq 'set KEY= removes the key' ([regex]::Matches($after, '(?m)^DOCKER_MIRROR_TAG_INCLUDE_HOST=')).Count 0
    AssertTrue 'set KEY= keeps the comment' $after.StartsWith('# leading comment') $after

    # ---- 8. unset removes the key; missing key/file is a no-op
    WriteConfigText $Cfg ('DOCKER_MIRROR_REP=registry.example.com/ns/img' + $NL + 'DOCKER_TRANSPORT_SERVER_HOST=relay.example' + $NL)
    $r = RunCapture @('config', 'unset', 'DOCKER_TRANSPORT_SERVER_HOST')
    AssertEq 'unset exit 0' $r.Exit 0
    AssertEq 'unset removes the key' ([regex]::Matches((ReadText $Cfg), '(?m)^DOCKER_TRANSPORT_SERVER_HOST=')).Count 0
    $before = FileHash $Cfg
    $r = RunCapture @('config', 'unset', 'DOCKER_TRANSPORT_SERVER_HOST')
    AssertEq 'unset missing key is a no-op (exit)' $r.Exit 0
    AssertEq 'unset missing key is a no-op (content)' (FileHash $Cfg) $before
    $Missing = Join-Path $Work 'no-such-file\config'
    $env:IRELAY_CONFIG = $Missing
    $r = RunCapture @('config', 'unset', 'DOCKER_TRANSPORT_SERVER_HOST')
    AssertEq 'unset missing file is a no-op' $r.Exit 0
    AssertTrue 'unset missing file creates nothing' (-not (Test-Path -LiteralPath $Missing)) $Missing
    $env:IRELAY_CONFIG = $null

    # ---- 9. unknown keys and invalid values are controlled failures
    $before = FileHash $Cfg
    $r = RunCapture @('config', 'set', 'NOPE=1')
    AssertEq 'set unknown key exit 1' $r.Exit 1
    AssertEq 'set unknown key frozen message' $r.Err ("irelay: unknown config key: NOPE" + $NL)
    AssertEq 'set unknown key does not write' (FileHash $Cfg) $before
    $r = RunCapture @('config', 'unset', 'NOPE')
    AssertEq 'unset unknown key exit 1' $r.Exit 1
    AssertEq 'unset unknown key frozen message' $r.Err ("irelay: unknown config key: NOPE" + $NL)
    $before = FileHash $Cfg
    $r = RunCapture @('config', 'set', 'DOCKER_MIRROR_TAG_INCLUDE_HOST=9')
    AssertEq 'set invalid value exit 1' $r.Exit 1
    AssertEq 'set invalid value frozen message' $r.Err ("irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_HOST: 9" + $NL)
    AssertEq 'set invalid value does not write' (FileHash $Cfg) $before

    # ---- 10. set appends when the key is absent
    WriteConfigText $Cfg ('DOCKER_MIRROR_REP=registry.example.com/ns/img' + $NL)
    $r = RunCapture @('config', 'set', 'DOCKER_TRANSPORT_SERVER_HOST=relay.example')
    AssertEq 'set append exit 0' $r.Exit 0
    $after = ReadText $Cfg
    AssertTrue 'set appends an absent key' $after.Contains('DOCKER_TRANSPORT_SERVER_HOST=relay.example' + $NL) $after
    AssertTrue 'set append keeps the original key' $after.Contains('DOCKER_MIRROR_REP=registry.example.com/ns/img' + $NL) $after

    # ---- 11. no temp files left behind after set/unset
    AssertNoLeftovers 'no temp files left behind after set/unset'

    # ---- 12. set requires exactly one KEY=VALUE argument
    WriteConfigText $Cfg ('DOCKER_MIRROR_REP=registry.example.com/ns/img' + $NL + 'DOCKER_MIRROR_TAG_INCLUDE_HOST=0' + $NL)
    $before = FileHash $Cfg
    $r = RunCapture @('config', 'set', 'DOCKER_MIRROR_TAG_INCLUDE_HOST', '1')
    AssertEq 'set two args exit 1' $r.Exit 1
    AssertEq 'set two args frozen usage' $r.Err ($Usage + $NL)
    AssertEq 'set two args leaves the file untouched' (FileHash $Cfg) $before
    $r = RunCapture @('config', 'set', 'DOCKER_MIRROR_TAG_INCLUDE_HOST=1', 'extra')
    AssertEq 'set extra arg exit 1' $r.Exit 1
    AssertEq 'set extra arg frozen usage' $r.Err ($Usage + $NL)
    AssertEq 'set extra arg leaves the file untouched' (FileHash $Cfg) $before

    # ---- 13. backslashes in values are written and read verbatim
    $r = RunCapture @('config', 'set', 'DOCKER_TRANSPORT_SERVER_HOST=DOM\user')
    AssertEq 'set backslash exit 0' $r.Exit 0
    $after = ReadText $Cfg
    AssertTrue 'set writes backslash verbatim' $after.Contains('DOCKER_TRANSPORT_SERVER_HOST=DOM\user' + $NL) $after
    $r = RunCapture @('config', 'get', 'DOCKER_TRANSPORT_SERVER_HOST')
    AssertEq 'get returns backslash verbatim' $r.Out ('DOM\user' + $NL)

    # ---- 14. an explicit empty argument differs from no argument
    $r = RunCapture @('config', '')
    AssertEq 'config empty arg exit 1' $r.Exit 1
    AssertEq 'config empty arg frozen usage' $r.Err ($Usage + $NL)
    $r = RunCapture @('config', 'get', '')
    AssertEq 'config get empty key exit 1' $r.Exit 1
    AssertEq 'config get empty key message' $r.Err ('irelay: unknown config key: ' + $NL)
    $r = RunCapture @('config')
    AssertEq 'config without args still shows' $r.Exit 0
    AssertEq 'config without args prints four lines' (($r.Out -split $NL).Count) 5

    # ---- 15. no temp files left behind after the new write paths
    AssertNoLeftovers 'no temp files left behind after arity/backslash writes'

    # ---- 16. config keys are case-insensitive; set writes canonical UPPERCASE
    WriteConfigText $Cfg ('DOCKER_MIRROR_REP=registry.example.com/ns/img' + $NL + 'docker_mirror_tag_include_host=0' + $NL)
    $r = RunCapture @('config', 'set', 'docker_mirror_tag_include_host=1')
    AssertEq 'lowercase set exit 0' $r.Exit 0
    $after = ReadText $Cfg
    AssertTrue 'lowercase set rewrites to canonical uppercase key' $after.Contains('DOCKER_MIRROR_TAG_INCLUDE_HOST=1' + $NL) $after
    AssertEq 'lowercase set leaves no lowercase key' ([regex]::Matches($after, '(?m)^docker_mirror_tag_include_host=')).Count 0
    $r = RunCapture @('config', 'get', 'docker_mirror_rep')
    AssertEq 'lowercase get returns REP' $r.Out ('registry.example.com/ns/img' + $NL)
    $r = RunCapture @('config', 'get', 'DOCKER_MIRROR_TAG_INCLUDE_HOST')
    AssertEq 'uppercase get returns 1' $r.Out ('1' + $NL)
    $r = RunCapture @('config', 'unset', 'docker_mirror_tag_include_host')
    AssertEq 'lowercase unset exit 0' $r.Exit 0
    AssertEq 'lowercase unset removes canonical line' ([regex]::Matches((ReadText $Cfg), '(?m)^DOCKER_MIRROR_TAG_INCLUDE_HOST=')).Count 0
    # ---- 17. non-interactive: -Yes plus a non-empty env REP is written verbatim.
    #     Read-Host prompting cannot be automated reliably here, so the prompt
    #     itself is covered by the sh pty test in tests/config-write.sh against
    #     the identical prompt format.
    $EnvCfg = Join-Path $Work 'envrep\config'
    $env:IRELAY_CONFIG = $EnvCfg
    [Environment]::SetEnvironmentVariable('DOCKER_MIRROR_REP', 'env.example.com/ns/img')
    $r = RunCapture @('config', 'init', '--yes', '--force')
    AssertEq 'env REP init exit 0' $r.Exit 0
    $envText = ReadText $EnvCfg
    AssertTrue 'env REP is written without prompting' $envText.Contains('DOCKER_MIRROR_REP=env.example.com/ns/img' + $NL) $envText
    AssertTrue 'env REP init prints no prompt' (-not $r.Out.Contains('DOCKER_MIRROR_REP [')) $r.Out
    [Environment]::SetEnvironmentVariable('DOCKER_MIRROR_REP', $null)
    $env:IRELAY_CONFIG = $null
} finally {
    $env:APPDATA = $SavedAppData
    $env:IRELAY_CONFIG = $SavedConfig
    foreach ($k in $SavedDocker.Keys) { [Environment]::SetEnvironmentVariable($k, $SavedDocker[$k]) }
    Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("$($Pass + $Fail) assertions: $Pass passed / $Fail failed")
if ($Fail -ne 0) { exit 1 }
exit 0
