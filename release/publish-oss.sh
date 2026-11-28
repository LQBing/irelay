#!/bin/sh
# publish-oss.sh -- publish a tagged irelay release to the OSS mirror.
#
# Usage: release/publish-oss.sh <version>
#
# Refuses a leading "v", a dirty tree, a missing v<version> tag, version skew
# between install.sh/install.ps1 and <version>, stale README URLs, EOL
# violations in the tag blobs, and any hash mismatch between the tag blobs and
# the committed SHA256SUMS. Uploads the *blob* bytes (raw serves these exact
# bytes), SHA256SUMS last, then latest.txt. latest.txt is reserved/unused by
# the installers. Does not create tags or push to git.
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
if [ -z "$version" ]; then
    die "用法: release/publish-oss.sh <version>"
fi
case "$version" in
    v*) die "版本号不要带前导 v（传入 <version>，例如 0.1.1）" ;;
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
git cat-file blob "$tag:SHA256SUMS" > "$work/SHA256SUMS" 2>/dev/null || die "tag $tag 中缺少 SHA256SUMS"
[ -s "$work/SHA256SUMS" ] || die "tag $tag 的 SHA256SUMS 为空"

# --- version lockstep (README + both installers must agree) ---
git cat-file blob "$tag:install.sh" | grep -Fxq "VERSION=\"$version\"" \
    || die "install.sh 的 VERSION 不等于 $version"
git cat-file blob "$tag:install.ps1" | grep -Fxq "\$VERSION = '$version'" \
    || die "install.ps1 的 \$VERSION 不等于 $version"
git cat-file blob "$tag:README.md" | grep -Fq "v$version" \
    || die "README.md 未包含 v$version"
if git cat-file blob "$tag:README.md" | grep -Fq '0.1.0'; then
    die "README.md 仍包含旧 0.1.0 安装 URL"
fi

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
lf_only "$work/SHA256SUMS" "SHA256SUMS"

# --- recompute sums from blobs; compare order-independent name->hash map ---
( cd "$work" && sha256sum -b $FILES ) > "$work/.recomputed" || die "重算 SHA256SUMS 失败"
normalize_map() { # "hash *name" -> sorted "name hash"
    awk '{ h=$1; n=$2; sub(/^\*/, "", n); print n, h }' "$1" | LC_ALL=C sort
}
normalize_map "$work/.recomputed" > "$work/.map_new"
normalize_map "$work/SHA256SUMS" > "$work/.map_old"
if ! cmp -s "$work/.map_new" "$work/.map_old"; then
    printf 'publish-oss: committed SHA256SUMS 与 blob 重算不一致\n' >&2
    diff -u "$work/.map_old" "$work/.map_new" >&2 || true
    die "校验和不一致，拒绝发布"
fi

# --- upload blob bytes; SHA256SUMS last, then latest.txt ---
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
