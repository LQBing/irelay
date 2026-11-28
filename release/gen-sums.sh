#!/bin/sh
# gen-sums.sh -- regenerate the repo-root SHA256SUMS from the worktree payloads.
#
# FILES order is fixed and matches publish-oss.sh. Output is
# "<sha256> *<name>" (sha256sum binary mode) with LF, written to the repo root
# regardless of the current directory. Run this before the release commit so
# the committed sums match the blobs that will be tagged.
set -eu
LC_ALL=C
export LC_ALL

FILES="irelay.sh irelay.bat install.sh install.ps1 install.cmd"

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"

for f in $FILES; do
    [ -f "$f" ] || { printf 'gen-sums: 缺少文件 %s\n' "$f" >&2; exit 1; }
done

# Binary mode (-b) yields "hash *name", matching the installer parsers,
# and hashes the exact bytes (so CRLF payloads hash as CRLF).
sha256sum -b $FILES > SHA256SUMS
