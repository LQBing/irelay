#!/bin/sh
# gen-sums.sh -- write SHA256SUMS for the release payloads.
#
# Usage: release/gen-sums.sh [output]
#
# Defaults to <repo>/release/dist/SHA256SUMS. Fixed payload order, sha256sum
# binary mode ("hash *name") and LF, and relative outputs resolve against the
# repo root so the result does not depend on the caller's cwd.
set -eu
LC_ALL=C
export LC_ALL

FILES="irelay.sh irelay.bat install.sh install.ps1 install.cmd"

die() {
    printf 'gen-sums: %s\n' "$1" >&2
    exit 1
}

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"

out=${1:-release/dist/SHA256SUMS}
case "$out" in
    /*) ;;
    *) out="$repo_root/$out" ;;
esac
out_dir=$(dirname "$out")
mkdir -p "$out_dir" || die "无法创建输出目录: $out_dir"

for f in $FILES; do
    [ -f "$f" ] || die "缺少文件 $f"
done

# Binary mode (-b) yields "hash *name", matching the installer parsers, and
# hashes the exact bytes (so CRLF payloads hash as CRLF).
sha256sum -b $FILES > "$out" || die "写入 $out 失败"
