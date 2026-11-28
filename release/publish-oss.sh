#!/bin/sh
# publish-oss.sh -- publish a tagged irelay release to the OSS mirror.
#
# Usage: release/publish-oss.sh <version>
#
# Refuses a leading "v", a dirty tree, a missing v<version> tag, version skew
# between install.sh/install.ps1 and <version>, stale README URLs, and EOL
# violations in the tag blobs. Rebuilds SHA256SUMS from the tag blobs, uploads
# the five payloads (blob bytes) -> SHA256SUMS -> latest.txt, then prints the
# public URLs. SHA256SUMS is a release artifact and is never committed. Does
# not create tags or push to git.
set -eu
LC_ALL=C
export LC_ALL

OSS_ROOT="oss://lqbing/irelay"
PUBLIC_ROOT="https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay"
# Fixed payload order; identical to release/gen-sums.sh.
FILES="irelay.sh irelay.bat install.sh install.ps1 install.cmd"

die() {
    printf 'publish-oss: %s\n' "$1" >&2
    exit 1
}

version=${1:-}
[ -n "$version" ] || die "用法: release/publish-oss.sh <version>"
case "$version" in
    v*) die "版本号不要带前导 v（传入 <version>，例如 0.1.2）" ;;
    *[!0-9A-Za-z._-]*) die "版本号含非法字符: $version" ;;
esac
tag="v$version"

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"

[ -z "$(git status --porcelain)" ] || die "工作树有未提交的改动，拒绝发布"
[ -n "$(git tag -l "$tag")" ] || die "缺少 tag $tag"
command -v ossutil >/dev/null 2>&1 || die "找不到 ossutil"

work=$(mktemp -d "${TMPDIR:-/tmp}/irelay-publish.XXXXXX") || die "mktemp 失败"
trap 'rm -rf "$work"' EXIT INT TERM

# Populate the temp dir with the tag's blob bytes.
for f in $FILES; do
    git cat-file blob "$tag:$f" > "$work/$f" 2>/dev/null || die "无法读取 blob $tag:$f"
    [ -s "$work/$f" ] || die "blob $tag:$f 为空"
done

# --- version lockstep (README + both installers must agree) ---
git cat-file blob "$tag:install.sh" | grep -Fxq "VERSION=\"$version\"" \
    || die "install.sh 的 VERSION 不等于 $version"
git cat-file blob "$tag:install.ps1" | grep -Fxq "\$VERSION = '$version'" \
    || die "install.ps1 的 \$VERSION 不等于 $version"
git cat-file blob "$tag:README.md" | grep -Fq "v$version" \
    || die "README.md 未包含 v$version"
git cat-file blob "$tag:README.md" | grep -Fq "/$version/" \
    || die "README.md 未包含 /$version/ 安装 URL"

# --- EOL assertions on the blob bytes ---
count_bytes() { # $1=file $2=tr-set
    tr -dc "$2" < "$1" | wc -c | tr -d ' '
}
crlf_only() { # CRLF present and no lone LF
    cr=$(count_bytes "$1" '\r')
    lf=$(count_bytes "$1" '\n')
    [ "$cr" -gt 0 ] || die "$2: 缺少 CR（应为 CRLF）"
    [ "$cr" -eq "$lf" ] || die "$2: 含孤立 LF（CR=$cr LF=$lf）"
}
lf_only() { # no CR at all
    cr=$(count_bytes "$1" '\r')
    [ "$cr" -eq 0 ] || die "$2: 含 CR（应为纯 LF）"
}
for f in $FILES; do
    case "$f" in
        *.bat | *.cmd | *.ps1) crlf_only "$work/$f" "$f" ;;
        *.sh) lf_only "$work/$f" "$f" ;;
    esac
done

# --- rebuild SHA256SUMS from the tag blobs ---
( cd "$work" && sha256sum -b $FILES ) > "$work/SHA256SUMS" || die "生成 SHA256SUMS 失败"
lf_only "$work/SHA256SUMS" "SHA256SUMS"
[ "$(wc -l < "$work/SHA256SUMS" | tr -d ' ')" -eq 5 ] || die "SHA256SUMS 条目数不是 5"
listed=$(awk '{ n=$2; sub(/^\*/, "", n); printf "%s ", n }' "$work/SHA256SUMS")
listed=${listed% }
[ "$listed" = "$FILES" ] || die "SHA256SUMS 顺序/条目不符: $listed"

# --- upload blob bytes; SHA256SUMS after the payloads, then latest.txt ---
for f in $FILES; do
    ossutil cp -f "$work/$f" "$OSS_ROOT/$version/$f"
done
ossutil cp -f "$work/SHA256SUMS" "$OSS_ROOT/$version/SHA256SUMS"

printf '%s' "$version" > "$work/latest.txt"
ossutil cp -f "$work/latest.txt" "$OSS_ROOT/latest.txt"

printf '已发布 v%s\n' "$version"
for f in install.sh install.ps1 install.cmd irelay.sh irelay.bat SHA256SUMS; do
    printf '%s/%s/%s\n' "$PUBLIC_ROOT" "$version" "$f"
done
printf '%s/latest.txt\n' "$PUBLIC_ROOT"
printf '# latest.txt 为保留位，安装器不使用\n'
