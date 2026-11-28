#!/bin/sh
# tests/config-write.sh -- write-path tests for `irelay config init/set/unset`.
#
# POSIX sh (dash) only. Uses an isolated HOME and an isolated IRELAY_CONFIG so
# the developer's real config is never read or written, and performs no network
# or docker calls. Run from anywhere:
#
#   dash tests/config-write.sh
#
# Every assertion prints PASS or FAIL; the script exits 1 on the first failure
# (after printing the failing case), 0 when all assertions pass.

set -u
LC_ALL=C
export LC_ALL

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/irelay-cfg.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM

HOME="$WORK/home"
export HOME
unset XDG_CONFIG_HOME
CFG="$WORK/config"
export IRELAY_CONFIG="$CFG"
unset DOCKER_MIRROR_REP DOCKER_TRANSPORT_SERVER_HOST DOCKER_MIRROR_TAG_INCLUDE_HOST DOCKER_MIRROR_TAG_INCLUDE_DIGEST

USAGE='irelay: usage: irelay push <REF> | irelay pull <REF> | irelay --check | irelay config <show|showall|path|get|init|set|unset>'
PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
    printf 'PASS %s\n' "$1"
}

bad() {
    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n' "$1"
    [ $# -gt 1 ] && printf '     %s\n' "$2"
}

assert_eq() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi
}

assert_ne() {
    if [ "$2" != "$3" ]; then ok "$1"; else bad "$1" "values are equal: [$2]"; fi
}

assert_file() {
    if [ -f "$2" ]; then ok "$1"; else bad "$1" "missing file $2"; fi
}

assert_no_file() {
    if [ ! -e "$2" ]; then ok "$1"; else bad "$1" "file exists: $2"; fi
}

assert_mode() {
    # $1 label, $2 path, $3 expected octal mode
    mode=$(stat -c %a "$2" 2>/dev/null)
    assert_eq "$1" "$mode" "$3"
}

assert_lines() {
    # $1 label, $2 path, $3 expected line count
    lines=$(wc -l < "$2" | tr -d ' ')
    assert_eq "$1" "$lines" "$3"
}

run() {
    # runs irelay with the environment cleared of the four DOCKER_* variables
    ( unset DOCKER_MIRROR_REP DOCKER_TRANSPORT_SERVER_HOST DOCKER_MIRROR_TAG_INCLUDE_HOST DOCKER_MIRROR_TAG_INCLUDE_DIGEST
      IRELAY_CONFIG="$CFG" dash "$ROOT/irelay.sh" "$@" )
}

run_capture() {
    # $@ = irelay args; sets RC, OUT, ERR in the caller
    OUT="$WORK/out"
    ERR="$WORK/err"
    run "$@" > "$OUT" 2> "$ERR"
    RC=$?
    OUT_TEXT=$(cat "$OUT")
    ERR_TEXT=$(cat "$ERR")
}

check_file() {
    run --check > "$WORK/check.out" 2> "$WORK/check.err"
    RC=$?
    CHECK_OUT=$(cat "$WORK/check.out")
    CHECK_ERR=$(cat "$WORK/check.err")
}

# ---- 1. init creates exactly four canonical lines, mode 600, LF, --check OK
run_capture config init --yes --rep=registry.example.com/ns/img --host=root@relay.example --switch-host=1 --switch-digest=1
assert_eq "init exit 0" "$RC" "0"
assert_file "init creates the config" "$CFG"
assert_mode "init mode is 600" "$CFG" "600"
assert_lines "init writes exactly four lines" "$CFG" "4"
expected=$(printf 'DOCKER_MIRROR_REP=registry.example.com/ns/img\nDOCKER_TRANSPORT_SERVER_HOST=root@relay.example\nDOCKER_MIRROR_TAG_INCLUDE_HOST=1\nDOCKER_MIRROR_TAG_INCLUDE_DIGEST=1\n')
actual=$(cat "$CFG")
assert_eq "init content is canonical" "$actual" "$expected"
if printf '%s' "$actual" | grep -q "$(printf '\r')"; then bad "init writes LF, not CRLF"; else ok "init writes LF, not CRLF"; fi
check_file
assert_eq "init candidate passes --check" "$RC" "0"
assert_eq "init --check stdout" "$CHECK_OUT" "OK"
assert_eq "init --check stderr empty" "$CHECK_ERR" ""

# ---- 2. a second init without --force fails and does not modify the file
before=$(cksum "$CFG")
run_capture config init --yes --rep=registry.example.com/alt/img
assert_eq "second init exit 1" "$RC" "1"
assert_eq "second init frozen message" "$ERR_TEXT" "irelay: config already exists: $CFG"
after=$(cksum "$CFG")
assert_eq "second init leaves the file untouched" "$after" "$before"

# ---- 3. init --force rewrites
run_capture config init --yes --force --rep=registry.example.com/alt/img
assert_eq "init --force exit 0" "$RC" "0"
assert_eq "init --force replaces REP" "$(grep '^DOCKER_MIRROR_REP=' "$CFG")" "DOCKER_MIRROR_REP=registry.example.com/alt/img"
assert_eq "init --force inherits HOST from the existing config" "$(grep '^DOCKER_TRANSPORT_SERVER_HOST=' "$CFG")" "DOCKER_TRANSPORT_SERVER_HOST=root@relay.example"
assert_eq "init --force inherits switches from the existing config" "$(grep '^DOCKER_MIRROR_TAG_INCLUDE_HOST=' "$CFG")" "DOCKER_MIRROR_TAG_INCLUDE_HOST=1"

# ---- 4. an invalid REP fails without creating or modifying the file
FRESH="$WORK/fresh/config"
CFG_SAVED=$CFG
CFG="$FRESH"
run_capture config init --yes --rep=bad
assert_eq "invalid REP exit 1" "$RC" "1"
assert_eq "invalid REP frozen message" "$ERR_TEXT" "irelay: invalid DOCKER_MIRROR_REP: bad"
assert_no_file "invalid REP does not create the file" "$FRESH"
CFG=$CFG_SAVED

before=$(cksum "$CFG")
run_capture config init --yes --force --rep=bad
assert_eq "invalid REP with --force exit 1" "$RC" "1"
assert_eq "invalid REP with --force does not modify" "$(cksum "$CFG")" "$before"

# ---- 5. no temp files left behind
leftovers=$(find "$WORK" -name '*.tmp*' -o -name '.irelay-config*' | wc -l | tr -d ' ')
assert_eq "no temp files left behind" "$leftovers" "0"

# ---- 6. set preserves comments/unknown lines and collapses duplicates
cat > "$CFG" <<EOF
# leading comment
UNKNOWN_KEY=keep-me
DOCKER_MIRROR_REP=registry.example.com/ns/img
DOCKER_MIRROR_TAG_INCLUDE_HOST=0
DOCKER_MIRROR_TAG_INCLUDE_HOST=1
DOCKER_MIRROR_TAG_INCLUDE_DIGEST=0
EOF
run_capture config get DOCKER_MIRROR_TAG_INCLUDE_HOST
assert_eq "duplicate keys: last value wins when read" "$OUT_TEXT" "1"
run_capture config set DOCKER_MIRROR_TAG_INCLUDE_HOST=0
assert_eq "set exit 0" "$RC" "0"
assert_eq "set preserves the leading comment" "$(head -n 1 "$CFG")" "# leading comment"
assert_eq "set preserves the unknown line" "$(sed -n '2p' "$CFG")" "UNKNOWN_KEY=keep-me"
assert_eq "duplicate keys collapse to one line" "$(grep -c '^DOCKER_MIRROR_TAG_INCLUDE_HOST=' "$CFG")" "1"
assert_eq "set writes the requested value" "$(grep '^DOCKER_MIRROR_TAG_INCLUDE_HOST=' "$CFG")" "DOCKER_MIRROR_TAG_INCLUDE_HOST=0"
check_file
assert_eq "set candidate passes --check" "$RC" "0"

# ---- 7. set KEY= removes the key without validation
run_capture config set DOCKER_MIRROR_TAG_INCLUDE_HOST=
assert_eq "set KEY= exit 0" "$RC" "0"
assert_eq "set KEY= removes the key" "$(grep -c '^DOCKER_MIRROR_TAG_INCLUDE_HOST=' "$CFG")" "0"
assert_eq "set KEY= keeps the comment" "$(head -n 1 "$CFG")" "# leading comment"

# ---- 8. unset removes the key; a missing key/file is a no-op
printf 'DOCKER_MIRROR_REP=registry.example.com/ns/img\nDOCKER_TRANSPORT_SERVER_HOST=relay.example\n' > "$CFG"
run_capture config unset DOCKER_TRANSPORT_SERVER_HOST
assert_eq "unset exit 0" "$RC" "0"
assert_eq "unset removes the key" "$(grep -c '^DOCKER_TRANSPORT_SERVER_HOST=' "$CFG")" "0"
before=$(cksum "$CFG")
run_capture config unset DOCKER_TRANSPORT_SERVER_HOST
assert_eq "unset missing key is a no-op (exit)" "$RC" "0"
assert_eq "unset missing key is a no-op (content)" "$(cksum "$CFG")" "$before"
CFG="$WORK/no-such-file"
run_capture config unset DOCKER_TRANSPORT_SERVER_HOST
assert_eq "unset missing file is a no-op" "$RC" "0"
assert_no_file "unset missing file creates nothing" "$CFG"
CFG=$CFG_SAVED

# ---- 9. unknown keys and invalid values are controlled failures
before=$(cksum "$CFG")
run_capture config set NOPE=1
assert_eq "set unknown key exit 1" "$RC" "1"
assert_eq "set unknown key frozen message" "$ERR_TEXT" "irelay: unknown config key: NOPE"
assert_eq "set unknown key does not write" "$(cksum "$CFG")" "$before"
run_capture config unset NOPE
assert_eq "unset unknown key exit 1" "$RC" "1"
assert_eq "unset unknown key frozen message" "$ERR_TEXT" "irelay: unknown config key: NOPE"
before=$(cksum "$CFG")
run_capture config set DOCKER_MIRROR_TAG_INCLUDE_HOST=9
assert_eq "set invalid value exit 1" "$RC" "1"
assert_eq "set invalid value frozen message" "$ERR_TEXT" "irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_HOST: 9"
assert_eq "set invalid value does not write" "$(cksum "$CFG")" "$before"

# ---- 10. set appends when the key is absent
printf 'DOCKER_MIRROR_REP=registry.example.com/ns/img\n' > "$CFG"
run_capture config set DOCKER_TRANSPORT_SERVER_HOST=relay.example
assert_eq "set append exit 0" "$RC" "0"
assert_eq "set appends an absent key" "$(grep '^DOCKER_TRANSPORT_SERVER_HOST=' "$CFG")" "DOCKER_TRANSPORT_SERVER_HOST=relay.example"
assert_eq "set append keeps the original key" "$(grep '^DOCKER_MIRROR_REP=' "$CFG")" "DOCKER_MIRROR_REP=registry.example.com/ns/img"

# ---- 11. no temp files left behind after set/unset
leftovers=$(find "$WORK" -name '*.tmp*' -o -name '.irelay-config*' | wc -l | tr -d ' ')
assert_eq "no temp files left behind after set/unset" "$leftovers" "0"

# ---- 12. set requires exactly one KEY=VALUE argument
printf 'DOCKER_MIRROR_REP=registry.example.com/ns/img\nDOCKER_MIRROR_TAG_INCLUDE_HOST=0\n' > "$CFG"
before=$(cksum "$CFG")
run_capture config set DOCKER_MIRROR_TAG_INCLUDE_HOST 1
assert_eq "set two args exit 1" "$RC" "1"
assert_eq "set two args frozen usage" "$ERR_TEXT" "$USAGE"
assert_eq "set two args leaves the file untouched" "$(cksum "$CFG")" "$before"
run_capture config set DOCKER_MIRROR_TAG_INCLUDE_HOST=1 extra
assert_eq "set extra arg exit 1" "$RC" "1"
assert_eq "set extra arg frozen usage" "$ERR_TEXT" "$USAGE"
assert_eq "set extra arg leaves the file untouched" "$(cksum "$CFG")" "$before"

# ---- 13. backslashes in values are written and read verbatim
run_capture config set 'DOCKER_TRANSPORT_SERVER_HOST=DOM\user'
assert_eq "set backslash exit 0" "$RC" "0"
assert_eq "set writes backslash verbatim" "$(grep '^DOCKER_TRANSPORT_SERVER_HOST=' "$CFG")" 'DOCKER_TRANSPORT_SERVER_HOST=DOM\user'
run_capture config get DOCKER_TRANSPORT_SERVER_HOST
assert_eq "get returns backslash verbatim" "$OUT_TEXT" 'DOM\user'

# ---- 14. an explicit empty argument differs from no argument
run_capture config ""
assert_eq "config empty arg exit 1" "$RC" "1"
assert_eq "config empty arg frozen usage" "$ERR_TEXT" "$USAGE"
run_capture config get ""
assert_eq "config get empty key exit 1" "$RC" "1"
assert_eq "config get empty key message" "$ERR_TEXT" "irelay: unknown config key: "
run_capture config
assert_eq "config without args still shows" "$RC" "0"
assert_eq "config without args prints four lines" "$(printf '%s\n' "$OUT_TEXT" | wc -l | tr -d ' ')" "4"

# ---- 15. no temp files left behind after the new write paths
leftovers=$(find "$WORK" -name '*.tmp*' -o -name '.irelay-config*' | wc -l | tr -d ' ')
assert_eq "no temp files left behind after arity/backslash writes" "$leftovers" "0"

# ---- 16. config keys are case-insensitive; set writes canonical UPPERCASE
printf 'DOCKER_MIRROR_REP=registry.example.com/ns/img\ndocker_mirror_tag_include_host=0\n' > "$CFG"
run_capture config set docker_mirror_tag_include_host=1
assert_eq "lowercase set exit 0" "$RC" "0"
assert_eq "lowercase set rewrites to canonical uppercase key" "$(grep '^DOCKER_MIRROR_TAG_INCLUDE_HOST=' "$CFG")" "DOCKER_MIRROR_TAG_INCLUDE_HOST=1"
assert_eq "lowercase set leaves no lowercase key" "$(grep -c '^docker_mirror_tag_include_host=' "$CFG")" "0"
run_capture config get docker_mirror_rep
assert_eq "lowercase get returns REP" "$OUT_TEXT" "registry.example.com/ns/img"
run_capture config get DOCKER_MIRROR_TAG_INCLUDE_HOST
assert_eq "uppercase get returns 1" "$OUT_TEXT" "1"
run_capture config unset docker_mirror_tag_include_host
assert_eq "lowercase unset exit 0" "$RC" "0"
assert_eq "lowercase unset removes canonical line" "$(grep -c '^DOCKER_MIRROR_TAG_INCLUDE_HOST=' "$CFG")" "0"

# ---- 17. non-interactive: --yes plus a non-empty env REP is written verbatim
ENVCFG="$WORK/envrep/config"
ENVOUT="$WORK/envrep.out"
ENVERR="$WORK/envrep.err"
( unset DOCKER_TRANSPORT_SERVER_HOST DOCKER_MIRROR_TAG_INCLUDE_HOST DOCKER_MIRROR_TAG_INCLUDE_DIGEST
  DOCKER_MIRROR_REP=env.example.com/ns/img IRELAY_CONFIG="$ENVCFG" dash "$ROOT/irelay.sh" config init --yes --force ) > "$ENVOUT" 2> "$ENVERR"
RC=$?
assert_eq "non-interactive env REP exit 0" "$RC" "0"
assert_eq "non-interactive env REP is written" "$(grep '^DOCKER_MIRROR_REP=' "$ENVCFG")" "DOCKER_MIRROR_REP=env.example.com/ns/img"
if grep -q 'DOCKER_MIRROR_REP \[' "$ENVERR"; then
    bad "non-interactive env prints no prompt"
else
    ok "non-interactive env prints no prompt"
fi

# ---- 18. interactive init always prompts, even when the env REP is set; the
#     answer is consumed (regression for a non-empty env suppressing the prompt).
#     `script` provides the pty; skip clearly when util-linux script is absent.
if command -v script >/dev/null 2>&1; then
    PTYCFG="$WORK/pty/config"
    PTY_ANS="$WORK/pty-answers"
    PTY_TR="$WORK/pty-transcript"
    printf 'new.example.com/ns/img\n\n\n\n' > "$PTY_ANS"
    ( unset DOCKER_TRANSPORT_SERVER_HOST DOCKER_MIRROR_TAG_INCLUDE_HOST DOCKER_MIRROR_TAG_INCLUDE_DIGEST
      DOCKER_MIRROR_REP=env.example.com/ns/img IRELAY_CONFIG="$PTYCFG" \
        script -qec "dash '$ROOT/irelay.sh' config init --force" /dev/null < "$PTY_ANS" ) > "$PTY_TR" 2>&1
    RC=$?
    assert_eq "pty init exit 0" "$RC" "0"
    for p in 'DOCKER_MIRROR_REP [' 'DOCKER_TRANSPORT_SERVER_HOST [' 'DOCKER_MIRROR_TAG_INCLUDE_HOST [' 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST ['; do
        if grep -Fq "$p" "$PTY_TR"; then
            ok "pty prompts $p"
        else
            bad "pty prompts $p" "prompt not found in transcript"
        fi
    done
    assert_eq "pty answer replaces the env default" "$(grep '^DOCKER_MIRROR_REP=' "$PTYCFG")" "DOCKER_MIRROR_REP=new.example.com/ns/img"
else
    printf 'SKIP pty prompts (util-linux script not available)\n'
fi

printf '%s assertions: %s passed / %s failed\n' "$((PASS + FAIL))" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
