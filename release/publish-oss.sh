#!/bin/sh
# publish-oss.sh -- publish a tagged irelay release to the OSS mirror.
#
# Usage: release/publish-oss.sh <version>
#
# Refuses to run on a dirty tree or without an existing v<version> tag. Builds
# SHA256SUMS for the four installable files in a temp directory (so the repo is
# left untouched), uploads them and a latest.txt to oss://lqbing/irelay/, and
# prints the public URLs. Does not create tags and never pushes to git.
set -eu
LC_ALL=C
export LC_ALL

OSS_ROOT="oss://lqbing/irelay"
PUBLIC_ROOT="https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay"
FILES="irelay.sh irelay.bat install.sh install.ps1"

die() {
    printf 'publish-oss: %s\n' "$1" >&2
    exit 1
}

version=${1:-}
if [ -z "$version" ]; then
    die "用法: release/publish-oss.sh <version>"
fi

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"

if [ -n "$(git status --porcelain)" ]; then
    die "工作树有未提交的改动，拒绝发布"
fi

if [ -z "$(git tag -l "v$version")" ]; then
    die "缺少 tag v$version"
fi

for f in $FILES; do
    [ -f "$f" ] || die "缺少文件 $f"
done

command -v ossutil >/dev/null 2>&1 || die "找不到 ossutil"

work=$(mktemp -d "${TMPDIR:-/tmp}/irelay-publish.XXXXXX") || die "mktemp 失败"
trap 'rm -rf "$work"' EXIT INT TERM

for f in $FILES; do
    cp "$f" "$work/$f"
done

(
    cd "$work"
    # shellcheck disable=SC2086
    sha256sum $FILES > SHA256SUMS
)

for f in $FILES SHA256SUMS; do
    ossutil cp -f "$work/$f" "$OSS_ROOT/$version/$f"
done

printf '%s' "$version" > "$work/latest.txt"
ossutil cp -f "$work/latest.txt" "$OSS_ROOT/latest.txt"

printf '已发布 v%s\n' "$version"
for f in install.sh install.ps1 irelay.sh irelay.bat SHA256SUMS; do
    printf '%s/%s/%s\n' "$PUBLIC_ROOT" "$version" "$f"
done
printf '%s/latest.txt\n' "$PUBLIC_ROOT"
