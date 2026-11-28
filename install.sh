#!/bin/sh
# install.sh -- irelay installer for Linux and macOS (POSIX sh).
#
# Downloads irelay.sh from the GitHub Release assets (or OSS when --prefer-oss),
# verifies it against SHA256SUMS from the same base, installs it atomically as
# "irelay", asks for the four settings, delegates config writing to the
# installed `irelay config init` and runs `irelay --check`.
# Never edits PATH, profile files or any registry. See docs/irelay-design.md §13.
set -u
LC_ALL=C
export LC_ALL

VERSION="0.1.2"
OSS_HOST="https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay"

PROG=irelay

die() {
    printf 'irelay-install: %s\n' "$1" >&2
    exit 1
}

usage() {
    cat >&2 <<'EOF'
用法: install.sh [选项]
  --version <v>        安装指定版本（默认 0.1.2，不要带前导 v）
  --source <base>      覆盖整个下载源（<base>/irelay.sh 与 <base>/SHA256SUMS）
  --prefer-oss         优先使用 OSS 源（也可设 IRELAY_SOURCE=oss）
  --insecure           跳过 SHA256 校验
  --from-file <path>   安装本地 irelay.sh，跳过下载与校验
  --bin-dir <dir>      指定安装目录
  --rep=<v>            DOCKER_MIRROR_REP
  --host=<v>           DOCKER_TRANSPORT_SERVER_HOST（可选，补货用）
  --switch-host=<0|1>  DOCKER_MIRROR_TAG_INCLUDE_HOST（默认 0）
  --switch-digest=<0|1> DOCKER_MIRROR_TAG_INCLUDE_DIGEST（默认 0）
  --yes                非交互，使用给定参数
  --dry-run            只打印将要执行的操作
  --reconfigure        重写配置（默认保留已有配置）
  --uninstall          删除已安装的二进制
  --purge              与 --uninstall 连用，同时删除配置
EOF
}

REP=""
HOST_VALUE=""
SWITCH_HOST=""
SWITCH_DIGEST=""
BIN_DIR=""
SOURCE=""
PREFER_OSS=0
INSECURE=0
FROM_FILE=""
ASSUME_YES=0
DRY_RUN=0
RECONFIGURE=0
UNINSTALL=0
PURGE=0
VERSION_OVERRIDE=""

need_value() {
    [ "$2" -ge 2 ] || die "参数 $1 需要一个值"
}

while [ "$#" -gt 0 ]; do
    arg=$1
    case "$arg" in
        --version) need_value "$arg" "$#"; VERSION_OVERRIDE=$2; shift 2 ;;
        --version=*) VERSION_OVERRIDE=${arg#*=}; shift ;;
        --source) need_value "$arg" "$#"; SOURCE=$2; shift 2 ;;
        --source=*) SOURCE=${arg#*=}; shift ;;
        --prefer-oss) PREFER_OSS=1; shift ;;
        --insecure) INSECURE=1; shift ;;
        --from-file) need_value "$arg" "$#"; FROM_FILE=$2; shift 2 ;;
        --from-file=*) FROM_FILE=${arg#*=}; shift ;;
        --bin-dir) need_value "$arg" "$#"; BIN_DIR=$2; shift 2 ;;
        --bin-dir=*) BIN_DIR=${arg#*=}; shift ;;
        -Portable) need_value "$arg" "$#"; BIN_DIR=$2; shift 2 ;;
        -Portable=*) BIN_DIR=${arg#*=}; shift ;;
        --rep) need_value "$arg" "$#"; REP=$2; shift 2 ;;
        --rep=*) REP=${arg#*=}; shift ;;
        --host) need_value "$arg" "$#"; HOST_VALUE=$2; shift 2 ;;
        --host=*) HOST_VALUE=${arg#*=}; shift ;;
        --switch-host) need_value "$arg" "$#"; SWITCH_HOST=$2; shift 2 ;;
        --switch-host=*) SWITCH_HOST=${arg#*=}; shift ;;
        --switch-digest) need_value "$arg" "$#"; SWITCH_DIGEST=$2; shift 2 ;;
        --switch-digest=*) SWITCH_DIGEST=${arg#*=}; shift ;;
        --yes|-y) ASSUME_YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --reconfigure) RECONFIGURE=1; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        --purge) PURGE=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) die "未知参数: $arg" ;;
    esac
done

[ -n "$VERSION_OVERRIDE" ] && VERSION=$VERSION_OVERRIDE
case "$VERSION" in
    '') die "版本号不能为空" ;;
    v*) die "版本号不要带前导 v（传入 <version>，例如 0.1.2）" ;;
    *[!0-9A-Za-z._-]*) die "版本号含非法字符: $VERSION" ;;
esac
GH_BASE="https://github.com/LQBing/irelay/releases/download/v$VERSION"
OSS_BASE="$OSS_HOST/$VERSION"

is_root() {
    [ "$(id -u)" -eq 0 ]
}

resolve_bin() {
    if [ -n "$BIN_DIR" ]; then
        printf '%s/%s' "$BIN_DIR" "$PROG"
        return
    fi
    if is_root; then
        printf '/usr/local/bin/%s' "$PROG"
    else
        printf '%s/.local/bin/%s' "$HOME" "$PROG"
    fi
}

resolve_config() {
    if [ -n "${IRELAY_CONFIG:-}" ]; then
        printf '%s' "$IRELAY_CONFIG"
        return
    fi
    rc_path="${XDG_CONFIG_HOME:-$HOME/.config}/irelay/config"
    if [ ! -e "$rc_path" ] && [ -e "$HOME/.irelay/config" ]; then
        rc_path="$HOME/.irelay/config"
    fi
    printf '%s' "$rc_path"
}

do_uninstall() {
    un_bin=$(resolve_bin)
    un_cfg=$(resolve_config)
    if [ "$DRY_RUN" -eq 1 ]; then
        printf 'would remove %s\n' "$un_bin"
        [ "$PURGE" -eq 1 ] && printf 'would remove %s\n' "$un_cfg"
        exit 0
    fi
    rm -f "$un_bin" || die "无法删除 $un_bin"
    printf '已删除 %s\n' "$un_bin"
    if [ "$PURGE" -eq 1 ]; then
        rm -f "$un_cfg" || die "无法删除 $un_cfg"
        printf '已删除 %s\n' "$un_cfg"
    fi
    exit 0
}

[ "$UNINSTALL" -eq 1 ] && do_uninstall

BIN=$(resolve_bin)
BIN_DIR=$(dirname "$BIN")
CFG=$(resolve_config)

build_sources() {
    if [ -n "$SOURCE" ]; then
        printf '%s' "$SOURCE"
        return
    fi
    if [ "$PREFER_OSS" -eq 1 ] || [ "${IRELAY_SOURCE:-}" = oss ]; then
        printf '%s %s' "$OSS_BASE" "$GH_BASE"
    else
        printf '%s %s' "$GH_BASE" "$OSS_BASE"
    fi
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | awk '{print $NF}'
    else
        return 1
    fi
}

fetch_url() {
    fu_url=$1
    fu_dest=$2
    if command -v curl >/dev/null 2>&1; then
        case "$fu_url" in
            *github.com*)
                curl -fsSL --connect-timeout 5 --max-time 60 -o "$fu_dest" "$fu_url" ;;
            *)
                curl -fsSL --connect-timeout 10 --max-time 300 -o "$fu_dest" "$fu_url" ;;
        esac
    elif command -v wget >/dev/null 2>&1; then
        case "$fu_url" in
            *github.com*)
                wget -q --connect-timeout=5 --read-timeout=60 --tries=1 --max-redirect=10 -O "$fu_dest" "$fu_url" ;;
            *)
                wget -q --connect-timeout=10 --read-timeout=300 --tries=1 --max-redirect=10 -O "$fu_dest" "$fu_url" ;;
        esac
    else
        return 1
    fi
}

sums_entry() {
    se_file=$1
    se_name=$2
    awk -v f="$se_name" '{ n=$2; sub(/^\*/, "", n); if (n==f) { print $1; exit } }' "$se_file"
}

download_verify() {
    dv_file=$1
    dv_dest=$2
    dv_sums="$dv_dest.sums"
    for dv_base in $(build_sources); do
        if ! fetch_url "$dv_base/$dv_file" "$dv_dest"; then
            continue
        fi
        if [ "$INSECURE" -eq 1 ]; then
            printf '已从 %s 下载 %s（未校验）\n' "$dv_base" "$dv_file" >&2
            return 0
        fi
        if ! fetch_url "$dv_base/SHA256SUMS" "$dv_sums"; then
            # 该源拿不到 SHA256SUMS：按设计换下一个源，不当作整体失败
            rm -f "$dv_dest" "$dv_sums"
            continue
        fi
        dv_want=$(sums_entry "$dv_sums" "$dv_file")
        dv_got=$(sha256_of "$dv_dest") || die "找不到可用的 sha256 工具"
        rm -f "$dv_sums"
        if [ -z "$dv_want" ]; then
            rm -f "$dv_dest"
            die "SHA256SUMS 中缺少 $dv_file 的条目"
        fi
        if [ "$dv_want" != "$dv_got" ]; then
            rm -f "$dv_dest"
            die "校验失败: $dv_file（期望 $dv_want，实际 $dv_got）"
        fi
        printf '已从 %s 下载并校验 %s\n' "$dv_base" "$dv_file" >&2
        return 0
    done
    return 1
}

if [ "$DRY_RUN" -eq 1 ]; then
    printf 'would install to %s\n' "$BIN"
    if [ -n "$FROM_FILE" ]; then
        printf 'from file %s\n' "$FROM_FILE"
    else
        printf 'from %s\n' "$(build_sources)"
    fi
    if [ "$RECONFIGURE" -eq 1 ] || [ ! -f "$CFG" ]; then
        printf 'would write config %s\n' "$CFG"
    else
        printf 'would keep config %s\n' "$CFG"
    fi
    exit 0
fi

TMP=$(mktemp "${TMPDIR:-/tmp}/irelay-install.XXXXXX") || die "mktemp 失败"
trap 'rm -f "$TMP" "$TMP.sums"' EXIT INT TERM

if [ -n "$FROM_FILE" ]; then
    [ -f "$FROM_FILE" ] || die "找不到文件: $FROM_FILE"
    cp "$FROM_FILE" "$TMP" || die "读取 $FROM_FILE 失败"
else
    download_verify irelay.sh "$TMP" || die "下载 irelay.sh 失败（所有源均不可用）"
fi

WRITE_CONFIG=0
if [ "$RECONFIGURE" -eq 1 ] || [ ! -f "$CFG" ]; then
    WRITE_CONFIG=1
fi

# Uniform prompt source: a `curl ... | sh` run has the script on stdin, so
# stdin is not a terminal even though a terminal exists. When stdin is not a
# tty, fall back to /dev/tty via fd 3. `command exec` keeps a failed open from
# being fatal under POSIX (a bare `exec` redirection error would abort the
# shell), and the `{ ...; } 2>/dev/null` group scopes the error to the probe so
# the shell's own stderr is restored afterwards.
if [ -t 0 ]; then
    exec 3<&0
    CAN_PROMPT=1
elif { command exec 3</dev/tty; } 2>/dev/null; then
    CAN_PROMPT=1
else
    CAN_PROMPT=0
fi

if [ "$WRITE_CONFIG" -eq 1 ]; then
    if [ -z "$REP" ]; then
        if [ "$ASSUME_YES" -eq 1 ] || [ "$CAN_PROMPT" -eq 0 ]; then
            die "DOCKER_MIRROR_REP 是必填项（非交互模式请用 --rep=<value>）"
        fi
        while :; do
            printf '请输入中转仓库 DOCKER_MIRROR_REP（必填）：' >&2
            IFS= read -r REP <&3 || REP=""
            [ -n "$REP" ] && break
            printf 'DOCKER_MIRROR_REP 不能为空，请重试。\n' >&2
        done
    fi
    if [ -z "$HOST_VALUE" ] && [ "$ASSUME_YES" -eq 0 ] && [ "$CAN_PROMPT" -eq 1 ]; then
        printf '请输入中转机地址 DOCKER_TRANSPORT_SERVER_HOST（可选，补货用，回车跳过）：' >&2
        IFS= read -r HOST_VALUE <&3 || HOST_VALUE=""
    fi
    if [ -z "$SWITCH_HOST" ]; then
        if [ "$ASSUME_YES" -eq 0 ] && [ "$CAN_PROMPT" -eq 1 ]; then
            printf '镜像 tag 是否包含 registry？(0=否 默认, 1=是)：' >&2
            IFS= read -r SWITCH_HOST <&3 || SWITCH_HOST=""
        fi
        [ -n "$SWITCH_HOST" ] || SWITCH_HOST=0
    fi
    if [ -z "$SWITCH_DIGEST" ]; then
        if [ "$ASSUME_YES" -eq 0 ] && [ "$CAN_PROMPT" -eq 1 ]; then
            printf '是否把输入 digest 编入 tag？(0=否 默认, 1=是)：' >&2
            IFS= read -r SWITCH_DIGEST <&3 || SWITCH_DIGEST=""
        fi
        [ -n "$SWITCH_DIGEST" ] || SWITCH_DIGEST=0
    fi
fi

mkdir -p "$BIN_DIR" || die "无法创建安装目录: $BIN_DIR"
TMP_BIN="$BIN_DIR/.$PROG.tmp.$$"
cp "$TMP" "$TMP_BIN" || die "写入临时文件失败: $TMP_BIN"
chmod 755 "$TMP_BIN" || { rm -f "$TMP_BIN"; die "chmod 失败: $TMP_BIN"; }
mv -f "$TMP_BIN" "$BIN" || { rm -f "$TMP_BIN"; die "无法替换 $BIN"; }
printf '已安装 %s\n' "$BIN"

if [ "$WRITE_CONFIG" -eq 1 ]; then
    # Config writing is delegated to the just-installed tool: it owns the
    # canonical format, 0600 atomic write and validate-before-write (--check on
    # a candidate). The installer only keeps its /dev/tty prompts above.
    set -- config init --yes --rep "$REP" --host "$HOST_VALUE" --switch-host "$SWITCH_HOST" --switch-digest "$SWITCH_DIGEST"
    if [ "$RECONFIGURE" -eq 1 ]; then set -- "$@" --force; fi
    "$BIN" "$@" || exit 1
    printf '已写入配置 %s\n' "$CFG"
fi

case ":$PATH:" in
    *":$BIN_DIR:"*) : ;;
    *)
        printf '提示：%s 不在 PATH 中，请用完整路径调用：%s\n' "$BIN_DIR" "$BIN" >&2 ;;
esac

if [ "$WRITE_CONFIG" -eq 1 ]; then
    ( unset DOCKER_MIRROR_REP DOCKER_TRANSPORT_SERVER_HOST DOCKER_MIRROR_TAG_INCLUDE_HOST DOCKER_MIRROR_TAG_INCLUDE_DIGEST; "$BIN" --check ) || exit 1
fi

exit 0
