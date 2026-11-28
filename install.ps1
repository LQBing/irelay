# install.ps1 -- irelay installer for Windows.
#
# Downloads irelay.bat from GitHub raw (or OSS with -PreferOss), verifies it
# against SHA256SUMS from the same base, installs it atomically, asks for the
# four settings, delegates config writing to the installed `irelay config init`
# and runs `irelay --check`. Never edits PATH, profile files or the registry;
# when the target directory is not on PATH it prints the full invocation.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 [options]
#
# See docs/irelay-design.md §13.
[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$Source = '',
    [switch]$PreferOss,
    [switch]$Insecure,
    [string]$FromFile = '',
    [string]$Portable = '',
    [string]$Rep = '',
    [Alias('Host', 'RelayHost')]
    [string]$MirrorHost = '',
    [string]$SwitchHost = '',
    [string]$SwitchDigest = '',
    [switch]$Yes,
    [switch]$DryRun,
    [switch]$Reconfigure,
    [switch]$Uninstall,
    [switch]$Purge
)

$ErrorActionPreference = 'Stop'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}
$GH_HOST = 'https://raw.githubusercontent.com/LQBing/irelay'
$OSS_HOST = 'https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay'
$Prog = 'irelay'
$BinName = 'irelay.bat'
$VERSION = '0.1.1'
$VersionEffective = if ([string]::IsNullOrEmpty($Version)) { $VERSION } else { $Version }

function Fail([string]$message) {
    [Console]::Error.WriteLine("irelay-install: $message")
    exit 1
}

function Resolve-Sources {
    if (-not [string]::IsNullOrEmpty($Source)) { return @($Source) }
    $gh = "$GH_HOST/v$VersionEffective"
    $oss = "$OSS_HOST/$VersionEffective"
    if ($PreferOss -or $env:IRELAY_SOURCE -eq 'oss') { return @($oss, $gh) }
    return @($gh, $oss)
}

function Test-Writable([string]$dir) {
    try {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        $probe = Join-Path $dir ('.irelay-probe-' + [guid]::NewGuid().ToString('N'))
        [System.IO.File]::WriteAllText($probe, '')
        Remove-Item -LiteralPath $probe -Force
        return $true
    } catch {
        return $false
    }
}

function Resolve-Target {
    if (-not [string]::IsNullOrEmpty($Portable)) {
        return [pscustomobject]@{ Dir = $Portable; Bin = (Join-Path $Portable $BinName); OnPath = $false }
    }
    $localAppData = $env:LOCALAPPDATA
    $userApps = Join-Path $localAppData 'Microsoft\WindowsApps'
    if (Test-Writable $userApps) {
        return [pscustomobject]@{ Dir = $userApps; Bin = (Join-Path $userApps $BinName); OnPath = $true }
    }
    $progDir = Join-Path $localAppData 'Programs\irelay'
    return [pscustomobject]@{ Dir = $progDir; Bin = (Join-Path $progDir $BinName); OnPath = $false }
}

function Resolve-Config {
    if (-not [string]::IsNullOrEmpty($env:IRELAY_CONFIG)) { return $env:IRELAY_CONFIG }
    return (Join-Path $env:APPDATA 'irelay\config')
}

function Invoke-Fetch([string]$url, [string]$dest) {
    try {
        if ($url -match 'raw\.githubusercontent\.com') {
            $handler = New-Object System.Net.Http.HttpClientHandler
            $handler.ConnectTimeout = [TimeSpan]::FromSeconds(5)
            $client = New-Object System.Net.Http.HttpClient($handler)
            $client.Timeout = [TimeSpan]::FromSeconds(60)
            try {
                $response = $client.GetAsync($url).GetAwaiter().GetResult()
                if (-not $response.IsSuccessStatusCode) { return $false }
                $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                [System.IO.File]::WriteAllBytes($dest, $bytes)
            } finally {
                $client.Dispose()
            }
        } else {
            Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $dest -TimeoutSec 300
        }
        return $true
    } catch {
        return $false
    }
}

function Get-SumsEntry([string]$sumsFile, [string]$name) {
    foreach ($line in Get-Content -LiteralPath $sumsFile) {
        $parts = $line -split '\s+'
        if ($parts.Count -ge 2) {
            $n = $parts[1].TrimStart('*')
            if ($n -eq $name) { return $parts[0].ToLower() }
        }
    }
    return ''
}

function Get-Payload([string]$file, [string]$dest) {
    foreach ($base in (Resolve-Sources)) {
        if (-not (Invoke-Fetch "$base/$file" $dest)) { continue }
        if ($Insecure) {
            [Console]::Error.WriteLine("已从 $base 下载 $file（未校验）")
            return $true
        }
        $sums = "$dest.sums"
        if (-not (Invoke-Fetch "$base/SHA256SUMS" $sums)) {
            Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $sums -Force -ErrorAction SilentlyContinue
            continue
        }
        $want = Get-SumsEntry $sums $file
        Remove-Item -LiteralPath $sums -Force -ErrorAction SilentlyContinue
        if ([string]::IsNullOrEmpty($want)) {
            Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
            Fail "SHA256SUMS 中缺少 $file 的条目"
        }
        $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $dest).Hash.ToLower()
        if ($want -ne $got) {
            Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
            Fail "校验失败: $file（期望 $want，实际 $got）"
        }
        [Console]::Error.WriteLine("已从 $base 下载并校验 $file")
        return $true
    }
    return $false
}

$interactive = -not [Console]::IsInputRedirected
$cfgPath = Resolve-Config

if ($Uninstall) {
    if (-not [string]::IsNullOrEmpty($Portable)) {
        $target = [pscustomobject]@{ Dir = $Portable; Bin = (Join-Path $Portable $BinName); OnPath = $false }
    } else {
        $userApps = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
        $candidate = Join-Path $userApps $BinName
        if (Test-Path -LiteralPath $candidate) {
            $target = [pscustomobject]@{ Dir = $userApps; Bin = $candidate; OnPath = $true }
        } else {
            $progDir = Join-Path $env:LOCALAPPDATA 'Programs\irelay'
            $target = [pscustomobject]@{ Dir = $progDir; Bin = (Join-Path $progDir $BinName); OnPath = $false }
        }
    }
    if ($DryRun) {
        Write-Host "would remove $($target.Bin)"
        if ($Purge) { Write-Host "would remove $cfgPath" }
        exit 0
    }
    Remove-Item -LiteralPath $target.Bin -Force -ErrorAction SilentlyContinue
    Write-Host "已删除 $($target.Bin)"
    if ($Purge) {
        Remove-Item -LiteralPath $cfgPath -Force -ErrorAction SilentlyContinue
        Write-Host "已删除 $cfgPath"
    }
    exit 0
}

$target = Resolve-Target
$writeConfig = $Reconfigure -or (-not (Test-Path -LiteralPath $cfgPath))

if ($DryRun) {
    Write-Host "would install to $($target.Bin)"
    if (-not [string]::IsNullOrEmpty($FromFile)) {
        Write-Host "from file $FromFile"
    } else {
        Write-Host "from $((Resolve-Sources) -join ' ')"
    }
    if ($writeConfig) { Write-Host "would write config $cfgPath" } else { Write-Host "would keep config $cfgPath" }
    exit 0
}

$payload = Join-Path $env:TEMP ('irelay-payload-' + [guid]::NewGuid().ToString('N'))
try {
    if (-not [string]::IsNullOrEmpty($FromFile)) {
        if (-not (Test-Path -LiteralPath $FromFile)) { Fail "找不到文件: $FromFile" }
        Copy-Item -LiteralPath $FromFile -Destination $payload -Force
    } else {
        if (-not (Get-Payload $BinName $payload)) {
            Fail "下载 $BinName 失败（所有源均不可用）"
        }
    }

    if ($writeConfig) {
        if ([string]::IsNullOrEmpty($Rep)) {
            if ($Yes -or -not $interactive) {
                Fail 'DOCKER_MIRROR_REP 是必填项（非交互模式请用 -Rep）'
            }
            while ([string]::IsNullOrEmpty($Rep)) {
                $Rep = Read-Host '请输入中转仓库 DOCKER_MIRROR_REP（必填）'
            }
        }
        if ([string]::IsNullOrEmpty($MirrorHost) -and -not $Yes -and $interactive) {
            $MirrorHost = Read-Host '请输入中转机地址 DOCKER_TRANSPORT_SERVER_HOST（可选，补货用，回车跳过）'
        }
        if ([string]::IsNullOrEmpty($SwitchHost)) {
            if (-not $Yes -and $interactive) {
                $SwitchHost = Read-Host '镜像 tag 是否包含 registry？(0=否 默认, 1=是)'
            }
            if ([string]::IsNullOrEmpty($SwitchHost)) { $SwitchHost = '0' }
        }
        if ([string]::IsNullOrEmpty($SwitchDigest)) {
            if (-not $Yes -and $interactive) {
                $SwitchDigest = Read-Host '是否把输入 digest 编入 tag？(0=否 默认, 1=是)'
            }
            if ([string]::IsNullOrEmpty($SwitchDigest)) { $SwitchDigest = '0' }
        }
    }

    New-Item -ItemType Directory -Force -Path $target.Dir | Out-Null
    $tmpBin = Join-Path $target.Dir ('.' + $Prog + '.tmp.' + $PID + '.bat')
    Copy-Item -LiteralPath $payload -Destination $tmpBin -Force
    Move-Item -LiteralPath $tmpBin -Destination $target.Bin -Force
    Write-Host "已安装 $($target.Bin)"

    if ($writeConfig) {
        # Config writing is delegated to the just-installed tool so the
        # canonical format, owner-only ACL and validate-before-write live in
        # one place; the installer keeps only its prompts above.
        $initArgs = @('config', 'init', '--yes', '--rep', $Rep)
        if (-not [string]::IsNullOrEmpty($MirrorHost)) { $initArgs += @('--host', $MirrorHost) }
        if (-not [string]::IsNullOrEmpty($SwitchHost)) { $initArgs += @('--switch-host', $SwitchHost) }
        if (-not [string]::IsNullOrEmpty($SwitchDigest)) { $initArgs += @('--switch-digest', $SwitchDigest) }
        if ($Reconfigure) { $initArgs += '--force' }
        & $target.Bin @initArgs
        if ($LASTEXITCODE -ne 0) { exit 1 }
        Write-Host "已写入配置 $cfgPath"
    }

    if (-not $target.OnPath) {
        [Console]::Error.WriteLine("提示：$($target.Dir) 不在 PATH 中，请用完整路径调用：$($target.Bin)")
    }

    if ($writeConfig) {
        $env:DOCKER_MIRROR_REP = $null
        $env:DOCKER_TRANSPORT_SERVER_HOST = $null
        $env:DOCKER_MIRROR_TAG_INCLUDE_HOST = $null
        $env:DOCKER_MIRROR_TAG_INCLUDE_DIGEST = $null
        & $target.Bin --check
        if ($LASTEXITCODE -ne 0) { exit 1 }
    }
} catch {
    Fail $_.Exception.Message
} finally {
    Remove-Item -LiteralPath $payload -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath "$payload.sums" -Force -ErrorAction SilentlyContinue
}

exit 0
