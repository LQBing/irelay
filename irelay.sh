#!/bin/sh
# irelay.sh -- single-file Docker image relay tool.
#
# POSIX sh / dash only: no bash-only constructs (no double-bracket tests, no
# function-scoped variables, no arrays, no ANSI-C quoting, no substring
# slicing). LF line endings. See docs/SPEC.md and docs/irelay-design.md.
#
# This file implements CLI dispatch, the frozen validation order, environment
# validation (both tag switches and DOCKER_MIRROR_REP), reference parsing,
# CANON composition, tag escaping, the 128-character length rule, the
# `push` pipeline (pull -> tag -> push) and the `pull` pipeline (mirror pull,
# at most one relay restock over ssh with its exit code ignored, one retry,
# then tag back to <name:tag>). Success prints exactly two stdout lines, in
# this order: `IMAGE=<canonical input reference>` then `MIRROR=<REP:tag>`.
# Every controlled failure exits 1 with a frozen message, writes zero bytes to
# stdout and, for validation failures, never invokes docker.
#
# CRITICAL: `Foo/bar:1` is a LEGAL reference. docker's splitDockerDomain treats
# a first slash-separated element that is not all-lowercase as the registry
# domain, so `Foo/bar:1` means registry `foo` (lowercased) + image `bar:1` --
# exactly like `Docker.IO/alpine` meaning registry `docker.io` + `alpine`.
# Uppercase-path rejection requires an explicit registry whose path is
# uppercase, e.g. `registry.example.com/Foo/bar:1`. Do not "fix" this by
# rejecting every uppercase character in the input.
#
# INVARIANT: an invalid reference must never call docker and must never write
# to stdout. The two message helpers below are the only failure exits.

LC_ALL=C
export LC_ALL

# ---- frozen messages ------------------------------------------------------

usage_error() {
    printf 'irelay: usage: irelay push <REF> | irelay pull <REF> | irelay --check | irelay config <show|showall|path|get|init|set|unset>\n' >&2
    exit 1
}

invalid_ref() {
    # Echo the offending value literally: printf %s never reinterprets
    # $, ` or *. stdout is left untouched (zero-byte stdout on failure).
    printf 'irelay: invalid reference: %s\n' "$1" >&2
    exit 1
}

invalid_switch() {
    # $1 = variable name, $2 = offending value
    printf 'irelay: invalid %s: %s\n' "$1" "$2" >&2
    exit 1
}

rep_required() {
    printf 'irelay: DOCKER_MIRROR_REP is required\n' >&2
    exit 1
}

invalid_rep() {
    # Echo the offending REP literally, original case preserved.
    printf 'irelay: invalid DOCKER_MIRROR_REP: %s\n' "$1" >&2
    exit 1
}

tag_too_long() {
    # $1 = UN-truncated encoded length (never the shortened one)
    printf 'irelay: mirror tag too long: %s > 128\n' "$1" >&2
    exit 1
}

pull_failed() {
    printf 'irelay: docker pull failed: %s\n' "$1" >&2
    exit 1
}

tag_failed() {
    printf 'irelay: docker tag failed: %s -> %s\n' "$1" "$2" >&2
    exit 1
}

push_failed() {
    printf 'irelay: docker push failed: %s\n' "$1" >&2
    exit 1
}

cannot_read_config() {
    # $1 = config path: missing is not an error, but a path that exists and
    # cannot be read (e.g. a directory) is a controlled failure.
    printf 'irelay: cannot read config: %s\n' "$1" >&2
    exit 1
}

config_already_exists() {
    printf 'irelay: config already exists: %s\n' "$1" >&2
    exit 1
}

unknown_config_key() {
    printf 'irelay: unknown config key: %s\n' "$1" >&2
    exit 1
}

cannot_write_config() {
    printf 'irelay: cannot write config: %s\n' "$1" >&2
    exit 1
}

# ---- config file resolution ----------------------------------------------
# Precedence per setting: non-empty environment variable > config file >
# default. An EMPTY environment value counts as unset (it falls through to the
# config file, then to the default), which keeps behaviour identical when no
# config file exists and avoids an sh/cmd divergence (cmd cannot portably
# represent a defined-but-empty variable). The config file is PARSED, never
# sourced or eval'd.

# trim_spaces STRING -> STRING on stdout with leading and trailing ASCII spaces
# (0x20 only) removed.
trim_spaces() {
    ts_in=$1
    while [ "${ts_in# }" != "$ts_in" ]; do ts_in=${ts_in# }; done
    while [ "${ts_in% }" != "$ts_in" ]; do ts_in=${ts_in% }; done
    printf '%s' "$ts_in"
}

# load_config -- read the config file (if any) into cfg_rep / cfg_host /
# cfg_hsh / cfg_hdg. Path selection: IRELAY_CONFIG when non-empty selects
# exactly that file; otherwise ${XDG_CONFIG_HOME:-$HOME/.config}/irelay/config,
# falling back to $HOME/.irelay/config when the former does not exist.
# Format: one KEY=VALUE per line, split at the FIRST '='; '#'-leading and blank
# lines ignored; only the four known keys are honoured (case-insensitively),
# unknown keys are silently ignored; a trailing CR is stripped so CRLF works.
# resolve_config_path -- set rc_resolved to the path used by `config path` and
# by config init/set/unset. Selection matches install.sh's resolve_config: a
# non-empty IRELAY_CONFIG wins, otherwise the XDG path, falling back to the
# legacy $HOME/.irelay/config only when the XDG path is absent AND the legacy
# file exists. Keeping the two resolvers identical means an install, its
# post-write --check and --uninstall --purge all name the same file.
resolve_config_path() {
    if [ -n "${IRELAY_CONFIG:-}" ]; then
        rc_resolved=$IRELAY_CONFIG
        return 0
    fi
    rc_resolved="${XDG_CONFIG_HOME:-$HOME/.config}/irelay/config"
    if [ ! -e "$rc_resolved" ] && [ -e "$HOME/.irelay/config" ]; then
        rc_resolved="$HOME/.irelay/config"
    fi
}

# parse_config_file PATH -- reset cfg_rep / cfg_host / cfg_hsh / cfg_hdg and
# parse PATH into them. A missing PATH leaves all four empty (defaults).
# Readability is checked here: an existing path that is a directory or is not
# readable is a controlled failure. Used by load_config (resolved path) and by
# `config init --force` (the file whose values become prompt defaults).
parse_config_file() {
    pcf_path=$1

    cfg_rep=''
    cfg_host=''
    cfg_hsh=''
    cfg_hdg=''

    [ -e "$pcf_path" ] || return 0
    if [ -d "$pcf_path" ] || [ ! -r "$pcf_path" ]; then
        cannot_read_config "$pcf_path"
    fi

    pcf_cr=$(printf '\r')
    while IFS= read -r pcf_line || [ -n "$pcf_line" ]; do
        case "$pcf_line" in
            *"$pcf_cr") pcf_line=${pcf_line%"$pcf_cr"} ;;
        esac
        pcf_line=$(trim_spaces "$pcf_line")
        [ -n "$pcf_line" ] || continue
        case "$pcf_line" in
            '#'*) continue ;;
        esac
        case "$pcf_line" in
            *=*) : ;;
            *) continue ;;
        esac
        pcf_key=$(trim_spaces "${pcf_line%%=*}")
        pcf_val=$(trim_spaces "${pcf_line#*=}")
        pcf_key_lc=$(printf '%s' "$pcf_key" | tr 'A-Z' 'a-z')
        case "$pcf_key_lc" in
            docker_mirror_rep)                cfg_rep=$pcf_val ;;
            docker_transport_server_host)     cfg_host=$pcf_val ;;
            docker_mirror_tag_include_host)   cfg_hsh=$pcf_val ;;
            docker_mirror_tag_include_digest) cfg_hdg=$pcf_val ;;
            *) : ;;
        esac
    done < "$pcf_path"
    return 0
}

load_config() {
    resolve_config_path
    parse_config_file "$rc_resolved"
}

# ---- config subcommand ----------------------------------------------------
# `config` is a read/write front end over the same file load_config parses.
# Validation is deliberately not duplicated: a candidate file is written to a
# temp path and the tool itself is run with --check on it, so the exact same
# grammar and frozen messages apply.

config_key_known() {
    ckk=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
    case "$ckk" in
        docker_mirror_rep|docker_transport_server_host|docker_mirror_tag_include_host|docker_mirror_tag_include_digest)
            return 0 ;;
    esac
    return 1
}

# effective_value VAR CFGVALUE -- set EV_VALUE and EV_SOURCE. A non-empty
# environment variable wins (env), then a non-empty config-file value (config),
# otherwise the value is empty and the source is default.
effective_value() {
    ev_var=$1
    ev_cfg=$2
    eval "ev_env=\${$ev_var:-}"
    if [ -n "$ev_env" ]; then
        EV_VALUE=$ev_env
        EV_SOURCE=env
    elif [ -n "$ev_cfg" ]; then
        EV_VALUE=$ev_cfg
        EV_SOURCE=config
    else
        EV_VALUE=''
        EV_SOURCE=default
    fi
}

config_cmd_show() {
    load_config

    effective_value DOCKER_MIRROR_REP "$cfg_rep"
    csv=$EV_VALUE; css=$EV_SOURCE
    [ -n "$csv" ] || csv='(unset)'
    printf 'DOCKER_MIRROR_REP=%s (%s)\n' "$csv" "$css"

    effective_value DOCKER_TRANSPORT_SERVER_HOST "$cfg_host"
    csv=$EV_VALUE; css=$EV_SOURCE
    [ -n "$csv" ] || csv='(empty)'
    printf 'DOCKER_TRANSPORT_SERVER_HOST=%s (%s)\n' "$csv" "$css"

    effective_value DOCKER_MIRROR_TAG_INCLUDE_HOST "$cfg_hsh"
    csv=$EV_VALUE; css=$EV_SOURCE
    [ -n "$csv" ] || csv=0
    printf 'DOCKER_MIRROR_TAG_INCLUDE_HOST=%s (%s)\n' "$csv" "$css"

    effective_value DOCKER_MIRROR_TAG_INCLUDE_DIGEST "$cfg_hdg"
    csv=$EV_VALUE; css=$EV_SOURCE
    [ -n "$csv" ] || csv=0
    printf 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST=%s (%s)\n' "$csv" "$css"
}

config_cmd_path() {
    resolve_config_path
    printf '%s\n' "$rc_resolved"
}

# showall_block NAME ENVVALUE CFGVALUE DEFAULT_DISPLAY EMPTY_EFFECTIVE --
# prints one `config showall` block: the setting name, the four 9-wide labels,
# and the effective value with its source. An absent/empty env or config value
# prints `(unset)`; an empty effective value prints EMPTY_EFFECTIVE.
showall_block() {
    sab_name=$1
    sab_env=$2
    sab_cfg=$3
    sab_def=$4
    sab_empty_eff=$5

    if [ -n "$sab_env" ]; then sab_env_d=$sab_env; else sab_env_d='(unset)'; fi
    if [ -n "$sab_cfg" ]; then sab_cfg_d=$sab_cfg; else sab_cfg_d='(unset)'; fi
    effective_value "$sab_name" "$sab_cfg"
    if [ -n "$EV_VALUE" ]; then sab_eff=$EV_VALUE; else sab_eff=$sab_empty_eff; fi
    printf '%s\n' "$sab_name"
    printf '  %-9s = %s\n' env "$sab_env_d"
    printf '  %-9s = %s\n' config "$sab_cfg_d"
    printf '  %-9s = %s\n' default "$sab_def"
    printf '  %-9s = %s (%s)\n' effective "$sab_eff" "$EV_SOURCE"
}

config_cmd_showall() {
    load_config
    resolve_config_path
    sa_path=$rc_resolved
    if [ -e "$sa_path" ]; then sa_state=present; else sa_state=missing; fi
    printf 'CONFIG_FILE=%s (%s)\n\n' "$sa_path" "$sa_state"
    showall_block DOCKER_MIRROR_REP "${DOCKER_MIRROR_REP:-}" "$cfg_rep" '(unset)' '(unset)'
    printf '\n'
    showall_block DOCKER_TRANSPORT_SERVER_HOST "${DOCKER_TRANSPORT_SERVER_HOST:-}" "$cfg_host" '(empty)' '(empty)'
    printf '\n'
    showall_block DOCKER_MIRROR_TAG_INCLUDE_HOST "${DOCKER_MIRROR_TAG_INCLUDE_HOST:-}" "$cfg_hsh" 0 0
    printf '\n'
    showall_block DOCKER_MIRROR_TAG_INCLUDE_DIGEST "${DOCKER_MIRROR_TAG_INCLUDE_DIGEST:-}" "$cfg_hdg" 0 0
}

config_cmd_get() {
    cg_key=$1
    config_key_known "$cg_key" || unknown_config_key "$cg_key"
    cg_key=$(printf '%s' "$cg_key" | tr 'a-z' 'A-Z')
    load_config
    case "$cg_key" in
        DOCKER_MIRROR_REP)                effective_value DOCKER_MIRROR_REP "$cfg_rep" ;;
        DOCKER_TRANSPORT_SERVER_HOST)     effective_value DOCKER_TRANSPORT_SERVER_HOST "$cfg_host" ;;
        DOCKER_MIRROR_TAG_INCLUDE_HOST)   effective_value DOCKER_MIRROR_TAG_INCLUDE_HOST "$cfg_hsh" ;;
        DOCKER_MIRROR_TAG_INCLUDE_DIGEST) effective_value DOCKER_MIRROR_TAG_INCLUDE_DIGEST "$cfg_hdg" ;;
    esac
    [ -n "$EV_VALUE" ] && printf '%s\n' "$EV_VALUE"
    return 0
}

# init_prompt_switch NAME DEFAULT -- one interactive switch prompt. Enter (or
# EOF) keeps DEFAULT; an exact 0/1 replaces it; anything else prints the
# `must be 0 or 1` line and re-prompts. Result is left in CII_SWITCH_VALUE.
init_prompt_switch() {
    ips_name=$1
    ips_def=$2
    while :; do
        printf '%s [%s]: ' "$ips_name" "$ips_def" >&2
        IFS= read -r ips_in || ips_in=''
        if [ -z "$ips_in" ]; then
            CII_SWITCH_VALUE=$ips_def
            return 0
        fi
        case "$ips_in" in
            0|1) CII_SWITCH_VALUE=$ips_in; return 0 ;;
            *) printf 'must be 0 or 1\n' >&2 ;;
        esac
    done
}

config_cmd_init() {
    cii_force=0
    cii_yes=0
    cii_rep=''
    cii_rep_set=0
    cii_host=''
    cii_host_set=0
    cii_hsh=''
    cii_hsh_set=0
    cii_hdg=''
    cii_hdg_set=0

    while [ "$#" -gt 0 ]; do
        cii_arg=$1
        case "$cii_arg" in
            --force) cii_force=1; shift ;;
            --yes|-y) cii_yes=1; shift ;;
            --rep) [ "$#" -ge 2 ] || usage_error; cii_rep=$2; cii_rep_set=1; shift 2 ;;
            --rep=*) cii_rep=${cii_arg#*=}; cii_rep_set=1; shift ;;
            --host) [ "$#" -ge 2 ] || usage_error; cii_host=$2; cii_host_set=1; shift 2 ;;
            --host=*) cii_host=${cii_arg#*=}; cii_host_set=1; shift ;;
            --switch-host) [ "$#" -ge 2 ] || usage_error; cii_hsh=$2; cii_hsh_set=1; shift 2 ;;
            --switch-host=*) cii_hsh=${cii_arg#*=}; cii_hsh_set=1; shift ;;
            --switch-digest) [ "$#" -ge 2 ] || usage_error; cii_hdg=$2; cii_hdg_set=1; shift 2 ;;
            --switch-digest=*) cii_hdg=${cii_arg#*=}; cii_hdg_set=1; shift ;;
            *) usage_error ;;
        esac
    done

    resolve_config_path
    cii_path=$rc_resolved

    if [ -e "$cii_path" ] && [ "$cii_force" -ne 1 ]; then
        config_already_exists "$cii_path"
    fi

    # Defaults, highest first: non-empty environment value, then the existing
    # file's value (only reachable with --force), then the built-in. Interactive
    # mode shows this default in brackets and keeps it on Enter; only an own
    # flag suppresses that key's prompt.
    cii_def_rep=${DOCKER_MIRROR_REP:-}
    cii_def_host=${DOCKER_TRANSPORT_SERVER_HOST:-}
    cii_def_hsh=${DOCKER_MIRROR_TAG_INCLUDE_HOST:-}
    cii_def_hdg=${DOCKER_MIRROR_TAG_INCLUDE_DIGEST:-}
    if [ -e "$cii_path" ]; then
        parse_config_file "$cii_path"
        [ -n "$cii_def_rep" ] || cii_def_rep=$cfg_rep
        [ -n "$cii_def_host" ] || cii_def_host=$cfg_host
        [ -n "$cii_def_hsh" ] || cii_def_hsh=$cfg_hsh
        [ -n "$cii_def_hdg" ] || cii_def_hdg=$cfg_hdg
    fi
    [ -n "$cii_def_hsh" ] || cii_def_hsh=0
    [ -n "$cii_def_hdg" ] || cii_def_hdg=0

    cii_inter=0
    if [ "$cii_yes" -eq 0 ] && [ -t 0 ]; then cii_inter=1; fi

    if [ "$cii_rep_set" -eq 1 ]; then
        cii_rep_val=$cii_rep
    elif [ "$cii_inter" -eq 1 ]; then
        while :; do
            if [ -n "$cii_def_rep" ]; then cii_show=$cii_def_rep; else cii_show=unset; fi
            printf 'DOCKER_MIRROR_REP [%s]: ' "$cii_show" >&2
            IFS= read -r cii_in || cii_in=''
            if [ -n "$cii_in" ]; then cii_rep_val=$cii_in; else cii_rep_val=$cii_def_rep; fi
            [ -n "$cii_rep_val" ] && break
            printf 'DOCKER_MIRROR_REP must not be empty, please retry.\n' >&2
        done
    else
        cii_rep_val=$cii_def_rep
        [ -n "$cii_rep_val" ] || rep_required
    fi

    if [ "$cii_host_set" -eq 1 ]; then
        cii_host_val=$cii_host
    elif [ "$cii_inter" -eq 1 ]; then
        if [ -n "$cii_def_host" ]; then cii_show=$cii_def_host; else cii_show=empty; fi
        printf 'DOCKER_TRANSPORT_SERVER_HOST [%s]: ' "$cii_show" >&2
        IFS= read -r cii_in || cii_in=''
        if [ -n "$cii_in" ]; then cii_host_val=$cii_in; else cii_host_val=$cii_def_host; fi
    else
        cii_host_val=$cii_def_host
    fi

    if [ "$cii_hsh_set" -eq 1 ]; then
        cii_hsh_val=$cii_hsh
    elif [ "$cii_inter" -eq 1 ]; then
        init_prompt_switch DOCKER_MIRROR_TAG_INCLUDE_HOST "$cii_def_hsh"
        cii_hsh_val=$CII_SWITCH_VALUE
    else
        cii_hsh_val=$cii_def_hsh
    fi

    if [ "$cii_hdg_set" -eq 1 ]; then
        cii_hdg_val=$cii_hdg
    elif [ "$cii_inter" -eq 1 ]; then
        init_prompt_switch DOCKER_MIRROR_TAG_INCLUDE_DIGEST "$cii_def_hdg"
        cii_hdg_val=$CII_SWITCH_VALUE
    else
        cii_hdg_val=$cii_def_hdg
    fi

    cii_rep=$cii_rep_val
    cii_host=$cii_host_val
    cii_hsh=$cii_hsh_val
    cii_hdg=$cii_hdg_val

    cii_dir=$(dirname "$cii_path")
    mkdir -p "$cii_dir" || cannot_write_config "$cii_path"
    # Same directory as the destination so the final mv is an atomic rename;
    # mktemp yields an unpredictable name created with 0600.
    cii_tmp=$(mktemp "$cii_dir/.irelay-config.XXXXXX") || cannot_write_config "$cii_path"

    if ! ( umask 077
        {
            printf 'DOCKER_MIRROR_REP=%s\n' "$cii_rep"
            printf 'DOCKER_TRANSPORT_SERVER_HOST=%s\n' "$cii_host"
            printf 'DOCKER_MIRROR_TAG_INCLUDE_HOST=%s\n' "$cii_hsh"
            printf 'DOCKER_MIRROR_TAG_INCLUDE_DIGEST=%s\n' "$cii_hdg"
        } > "$cii_tmp"
    ); then
        rm -f "$cii_tmp"
        cannot_write_config "$cii_path"
    fi
    chmod 600 "$cii_tmp" 2>/dev/null || true

    if ( unset DOCKER_MIRROR_REP DOCKER_TRANSPORT_SERVER_HOST DOCKER_MIRROR_TAG_INCLUDE_HOST DOCKER_MIRROR_TAG_INCLUDE_DIGEST
         IRELAY_CONFIG="$cii_tmp" "$IR_SELF" --check >/dev/null ); then
        mv -f "$cii_tmp" "$cii_path" || { rm -f "$cii_tmp"; cannot_write_config "$cii_path"; }
    else
        rm -f "$cii_tmp"
        exit 1
    fi
}

config_cmd_set() {
    cst_arg=$1
    case "$cst_arg" in
        *=*) : ;;
        *) usage_error ;;
    esac
    cst_key=${cst_arg%%=*}
    cst_val=${cst_arg#*=}
    config_key_known "$cst_key" || unknown_config_key "$cst_key"
    cst_key=$(printf '%s' "$cst_key" | tr 'a-z' 'A-Z')

    resolve_config_path
    cst_path=$rc_resolved

    if [ -e "$cst_path" ]; then
        if [ -d "$cst_path" ] || [ ! -r "$cst_path" ]; then
            cannot_read_config "$cst_path"
        fi
        cst_src=$cst_path
    else
        cst_src=/dev/null
        [ -n "$cst_val" ] || return 0
    fi

    cst_dir=$(dirname "$cst_path")
    mkdir -p "$cst_dir" || cannot_write_config "$cst_path"
    cst_tmp=$(mktemp "$cst_dir/.irelay-config.XXXXXX") || cannot_write_config "$cst_path"
    if [ -n "$cst_val" ]; then cst_write=1; else cst_write=0; fi

    # Pass key/value/flag through the environment: awk -v interprets backslash
    # escapes, which would corrupt values such as DOM\user, while ENVIRON hands
    # the bytes over verbatim (matching the Windows implementation).
    if ! ( umask 077
        IR_KEY=$cst_key IR_VAL=$cst_val IR_WR=$cst_write awk '
            BEGIN { key=ENVIRON["IR_KEY"]; val=ENVIRON["IR_VAL"]; wr=ENVIRON["IR_WR"] }
            {
                line = $0
                sub(/\r$/, "", line)
                t = line
                sub(/^ +/, "", t); sub(/ +$/, "", t)
                hit = 0
                if (t != "" && substr(t, 1, 1) != "#") {
                    eq = index(t, "=")
                    if (eq > 0) {
                        k = substr(t, 1, eq - 1)
                        sub(/^ +/, "", k); sub(/ +$/, "", k)
                        if (tolower(k) == tolower(key)) hit = 1
                    }
                }
                if (hit) {
                    if (!done && wr == 1) print key "=" val
                    done = 1
                    next
                }
                print line
            }
            END { if (!done && wr == 1) print key "=" val }
        ' "$cst_src" > "$cst_tmp"
    ); then
        rm -f "$cst_tmp"
        cannot_write_config "$cst_path"
    fi
    chmod 600 "$cst_tmp" 2>/dev/null || true

    if [ "$cst_write" -eq 1 ]; then
        if ( unset DOCKER_MIRROR_REP DOCKER_TRANSPORT_SERVER_HOST DOCKER_MIRROR_TAG_INCLUDE_HOST DOCKER_MIRROR_TAG_INCLUDE_DIGEST
             IRELAY_CONFIG="$cst_tmp" "$IR_SELF" --check >/dev/null ); then
            :
        else
            rm -f "$cst_tmp"
            exit 1
        fi
    fi

    mv -f "$cst_tmp" "$cst_path" || { rm -f "$cst_tmp"; cannot_write_config "$cst_path"; }
}

config_cmd_unset() {
    config_cmd_set "$1="
}

config_dispatch() {
    if [ "$#" -eq 0 ]; then
        config_cmd_show
        return 0
    fi
    cfd_action=$1
    shift
    case "$cfd_action" in
        show)
            [ "$#" -eq 0 ] || usage_error
            config_cmd_show ;;
        showall)
            [ "$#" -eq 0 ] || usage_error
            config_cmd_showall ;;
        path)
            [ "$#" -eq 0 ] || usage_error
            config_cmd_path ;;
        get)
            [ "$#" -eq 1 ] || usage_error
            config_cmd_get "$1" ;;
        init)
            config_cmd_init "$@" ;;
        set)
            [ "$#" -eq 1 ] || usage_error
            config_cmd_set "$1" ;;
        unset)
            [ "$#" -eq 1 ] || usage_error
            config_cmd_unset "$1" ;;
        *)
            usage_error ;;
    esac
}

# ---- grammar helpers ------------------------------------------------------

# valid_host HOST -- dot-separated labels, each
# [A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])? .
# Uppercase is allowed here; the domain is lowercased after validation.
valid_host() {
    vh_rest=$1
    [ -n "$vh_rest" ] || return 1
    case "$vh_rest" in
        .*|*.) return 1 ;;
    esac
    while :; do
        case "$vh_rest" in
            *.*) vh_comp=${vh_rest%%.*}; vh_rest=${vh_rest#*.} ;;
            *)   vh_comp=$vh_rest; vh_rest='' ;;
        esac
        [ -n "$vh_comp" ] || return 1
        case "$vh_comp" in
            *[!A-Za-z0-9-]*) return 1 ;;
            -*|*-) return 1 ;;
        esac
        [ -n "$vh_rest" ] || break
    done
    return 0
}

# valid_domain DOMAIN -- host (IPv4/name, case-insensitive) or an IPv6
# literal in brackets, each possibly followed by ':' and a numeric port.
# Port range is not checked: docker only requires ':[0-9]+'.
valid_domain() {
    vd_d=$1
    [ -n "$vd_d" ] || return 1
    case "$vd_d" in
        \[*)
            case "$vd_d" in
                *\]*) : ;;
                *) return 1 ;;
            esac
            vd_inside=${vd_d#?}
            vd_after=${vd_inside#*\]}
            vd_inside=${vd_inside%%\]*}
            [ -n "$vd_inside" ] || return 1
            case "$vd_inside" in *[!0-9A-Fa-f:]*) return 1 ;; esac
            case "$vd_inside" in *:*) : ;; *) return 1 ;; esac
            case "$vd_after" in
                '') : ;;
                :*)
                    vd_port=${vd_after#:}
                    case "$vd_port" in ''|*[!0-9]*) return 1 ;; esac
                    ;;
                *) return 1 ;;
            esac
            ;;
        *:*)
            vd_host=${vd_d%:*}
            vd_port=${vd_d##*:}
            case "$vd_host" in
                ''|*:*) return 1 ;;
            esac
            case "$vd_port" in ''|*[!0-9]*) return 1 ;; esac
            valid_host "$vd_host" || return 1
            ;;
        *)
            valid_host "$vd_d" || return 1
            ;;
    esac
    return 0
}

# valid_component COMP -- one repository path component:
#   [a-z0-9]+ ( ( "." | "_" | "__" | "-"+ ) [a-z0-9]+ )*
# i.e. alphanumeric runs joined by an allowed separator; no leading/trailing
# separator and no mixed separators such as ".." or "_.".
valid_component() {
    vc_comp=$1
    [ -n "$vc_comp" ] || return 1
    case "$vc_comp" in
        *[!a-z0-9._-]*) return 1 ;;
    esac
    case "$vc_comp" in
        [._-]*|*[._-]) return 1 ;;
    esac
    vc_rest=$vc_comp
    while [ -n "$vc_rest" ]; do
        vc_alnum=${vc_rest%%[!a-z0-9]*}
        [ -n "$vc_alnum" ] || return 1
        vc_rest=${vc_rest#"$vc_alnum"}
        [ -n "$vc_rest" ] || break
        vc_sep=${vc_rest%%[a-z0-9]*}
        vc_rest=${vc_rest#"$vc_sep"}
        case "$vc_sep" in
            .|_|__) : ;;
            -*)
                case "$vc_sep" in *[!-]*) return 1 ;; esac
                ;;
            *) return 1 ;;
        esac
        [ -n "$vc_rest" ] || return 1
    done
    return 0
}

# ---- reference parser -----------------------------------------------------

# parse_ref REF
# On success sets IR_DOMAIN, IR_PATH, IR_TAG, IR_DIGEST, IR_HAS_DIGEST,
# IR_IMAGE and returns 0. On failure it exits 1 through invalid_ref (never
# returns).
parse_ref() {
    pr_ref=$1

    # Any argument beginning with '-' is invalid input (covers -h / --help).
    case "$pr_ref" in
        -*) invalid_ref "$pr_ref" ;;
    esac
    [ -n "$pr_ref" ] || invalid_ref "$pr_ref"

    # A bare 64-character lowercase hex string is an identifier/digest, not a
    # repository name (docker: anchoredIdentifierRegexp ^[a-f0-9]{64}$).
    case "$pr_ref" in
        *[!a-f0-9]*) : ;;
        *)
            if [ "${#pr_ref}" -eq 64 ]; then invalid_ref "$pr_ref"; fi
            ;;
    esac

    # Split off an optional '@sha256:<hex>' digest at the first '@'.
    case "$pr_ref" in
        *@*)
            pr_name_tag=${pr_ref%%@*}
            pr_digest=${pr_ref#*@}
            case "$pr_digest" in
                *@*) invalid_ref "$pr_ref" ;;
            esac
            case "$pr_digest" in
                sha256:*) pr_hex=${pr_digest#sha256:} ;;
                *) invalid_ref "$pr_ref" ;;
            esac
            if [ "${#pr_hex}" -ne 64 ]; then invalid_ref "$pr_ref"; fi
            case "$pr_hex" in
                *[!0-9A-Fa-f]*) invalid_ref "$pr_ref" ;;
            esac
            pr_digest_hex=$(printf '%s' "$pr_hex" | tr 'A-F' 'a-f')
            pr_has_digest=1
            ;;
        *)
            pr_name_tag=$pr_ref
            pr_digest_hex=''
            pr_has_digest=0
            ;;
    esac

    # Split NAME:TAG using the colon of the LAST path segment only, so a
    # registry port (registry:5000/ns/img) is never mistaken for a tag colon.
    case "$pr_name_tag" in
        */*) pr_lastseg=${pr_name_tag##*/} ;;
        *)   pr_lastseg=$pr_name_tag ;;
    esac
    case "$pr_lastseg" in
        *:*)
            pr_tag=${pr_lastseg##*:}
            pr_name=${pr_name_tag%:*}
            [ -n "$pr_tag" ] || invalid_ref "$pr_ref"
            ;;
        *)
            pr_name=$pr_name_tag
            pr_tag=latest
            ;;
    esac

    # splitDockerDomain: with no '/', the domain is always docker.io. With a
    # '/', the first element is the domain when it contains '.' or ':',
    # equals "localhost", or is not all-lowercase. An uppercase first element
    # is therefore a registry, which is why Foo/bar is legal.
    case "$pr_name" in
        */*) pr_first=${pr_name%%/*}; pr_rest=${pr_name#*/} ;;
        *)   pr_first=''; pr_rest=$pr_name ;;
    esac
    if [ -n "$pr_first" ]; then
        pr_is_domain=0
        case "$pr_first" in
            *.*|*:*) pr_is_domain=1 ;;
            localhost) pr_is_domain=1 ;;
        esac
        if [ "$pr_is_domain" -eq 0 ]; then
            pr_first_lower=$(printf '%s' "$pr_first" | tr 'A-Z' 'a-z')
            if [ "$pr_first_lower" != "$pr_first" ]; then pr_is_domain=1; fi
        fi
        if [ "$pr_is_domain" -eq 1 ]; then
            pr_domain=$pr_first
            pr_path=$pr_rest
        else
            pr_domain=docker.io
            pr_path=$pr_name
        fi
    else
        pr_domain=docker.io
        pr_path=$pr_name
    fi

    # Registry host is case-insensitive: ASCII-lowercase only (A-Z -> a-z,
    # never A-F -- the IPv6 hex subset follows from A-Z). Then apply docker's
    # legacy default alias.
    pr_domain=$(printf '%s' "$pr_domain" | tr 'A-Z' 'a-z')
    if [ "$pr_domain" = index.docker.io ]; then pr_domain=docker.io; fi

    valid_domain "$pr_domain" || invalid_ref "$pr_ref"

    # library/ is injected ONLY for a single-segment path on docker.io.
    if [ "$pr_domain" = docker.io ]; then
        case "$pr_path" in
            */*) : ;;
            *)
                if [ -n "$pr_path" ]; then pr_path=library/$pr_path; fi
                ;;
        esac
    fi

    # Repository path: non-empty, already lowercase (never transformed here),
    # slash-separated non-empty components.
    [ -n "$pr_path" ] || invalid_ref "$pr_ref"
    case "$pr_path" in
        *[A-Z]*) invalid_ref "$pr_ref" ;;
        /*|*/|*//*) invalid_ref "$pr_ref" ;;
    esac
    pr_rest_path=$pr_path
    while [ -n "$pr_rest_path" ]; do
        case "$pr_rest_path" in
            */*) pr_comp=${pr_rest_path%%/*}; pr_rest_path=${pr_rest_path#*/} ;;
            *)   pr_comp=$pr_rest_path; pr_rest_path='' ;;
        esac
        [ -n "$pr_comp" ] || invalid_ref "$pr_ref"
        valid_component "$pr_comp" || invalid_ref "$pr_ref"
    done

    # Repository name limit is 255 characters, counted on domain + '/' + path
    # after normalization (including any injected library/).
    pr_name_len=$(( ${#pr_domain} + 1 + ${#pr_path} ))
    if [ "$pr_name_len" -gt 255 ]; then invalid_ref "$pr_ref"; fi

    # Tag grammar [\w][\w.-]{0,127}. Tags are case-sensitive, so uppercase is
    # valid here.
    if [ "${#pr_tag}" -gt 128 ]; then invalid_ref "$pr_ref"; fi
    case "$pr_tag" in
        [A-Za-z0-9_]*) : ;;
        *) invalid_ref "$pr_ref" ;;
    esac
    case "$pr_tag" in
        *[!A-Za-z0-9_.-]*) invalid_ref "$pr_ref" ;;
    esac

    IR_DOMAIN=$pr_domain
    IR_PATH=$pr_path
    IR_TAG=$pr_tag
    IR_DIGEST=$pr_digest_hex
    IR_HAS_DIGEST=$pr_has_digest

    # IMAGE = the canonical form of the INPUT reference. It always reflects the
    # input itself, so a digest the input carried is appended here even when
    # DOCKER_MIRROR_TAG_INCLUDE_DIGEST=0 (that switch only governs the CANON and
    # therefore the mirror tag, never this line).
    IR_IMAGE=$pr_domain/$pr_path:$pr_tag
    if [ "$pr_has_digest" = 1 ]; then
        IR_IMAGE=$IR_IMAGE@sha256:$pr_digest_hex
    fi
}

# ---- relay repository validation ------------------------------------------

# validate_rep REP
# Grammar: <registry>/<ns>/.../<image>, at least three slash-separated
# segments. The first segment is the registry (contains '.' or ':', or equals
# "localhost") and is ASCII-lowercased (A-Z only). The remaining segments obey
# the reference parser's repository path rules: already lowercase, non-empty,
# valid_component. No tag in the last segment and no digest anywhere.
# On success sets IR_REP to the lowercased-registry form. On failure exits 1
# through rep_required/invalid_rep (never returns).
validate_rep() {
    vr_rep=$1
    [ -n "$vr_rep" ] || rep_required

    case "$vr_rep" in
        *@*) invalid_rep "$vr_rep" ;;
    esac

    case "$vr_rep" in
        */*) vr_first=${vr_rep%%/*}; vr_rest=${vr_rep#*/} ;;
        *)   invalid_rep "$vr_rep" ;;
    esac

    # Registry host is case-insensitive: classify the ASCII-lowercased first
    # segment, so LOCALHOST/LocalHost are registries while Foo (-> foo) is not.
    vr_first_lc=$(printf '%s' "$vr_first" | tr 'A-Z' 'a-z')
    case "$vr_first_lc" in
        *.*|*:*|localhost) : ;;
        *) invalid_rep "$vr_rep" ;;
    esac

    # A ':' in the last path segment can only be a tag separator: a registry
    # port colon lives in the first segment.
    vr_last=${vr_rest##*/}
    case "$vr_last" in
        *:*) invalid_rep "$vr_rep" ;;
    esac

    # At least three segments overall means at least two after the registry.
    case "$vr_rest" in
        */*) : ;;
        *)   invalid_rep "$vr_rep" ;;
    esac

    # No empty segment: reject a leading, trailing or doubled '/'. Without the
    # trailing-slash check the component loop below never sees the final empty
    # segment (it ends when the remainder is empty), so `registry/ns/img/`
    # would slip through to docker as `.../img/:<tag>`.
    case "$vr_rest" in
        /*|*/|*//*) invalid_rep "$vr_rep" ;;
    esac

    vr_registry=$vr_first_lc
    valid_domain "$vr_registry" || invalid_rep "$vr_rep"

    case "$vr_rest" in
        *[A-Z]*) invalid_rep "$vr_rep" ;;
    esac
    vr_tail=$vr_rest
    while [ -n "$vr_tail" ]; do
        case "$vr_tail" in
            */*) vr_comp=${vr_tail%%/*}; vr_tail=${vr_tail#*/} ;;
            *)   vr_comp=$vr_tail; vr_tail='' ;;
        esac
        [ -n "$vr_comp" ] || invalid_rep "$vr_rep"
        valid_component "$vr_comp" || invalid_rep "$vr_rep"
    done

    vr_len=$(( ${#vr_registry} + 1 + ${#vr_rest} ))
    if [ "$vr_len" -gt 255 ]; then invalid_rep "$vr_rep"; fi

    IR_REP=$vr_registry/$vr_rest
}

# ---- canonical-tag encoding -----------------------------------------------

# escape_canon STRING -- encode STRING into a Docker-tag-safe body on stdout.
#   '_' -> '__'   '/' -> '_s'   ':' -> '_c'
#   '[' -> '_b'   ']' -> '_e'   '@' -> '_a'
# Everything else is copied unchanged. The walk is one character at a time, so
# a literal '_' is always expanded to '__' and never re-read as the introducer
# of a following escape -- that is what keeps the mapping injective
# (a_b/c -> a__b_sc, a/b_c -> a_sb__c) instead of colliding.
escape_canon() {
    ec_in=$1
    ec_out=''
    while [ -n "$ec_in" ]; do
        ec_c=${ec_in%"${ec_in#?}"}
        ec_in=${ec_in#?}
        case "$ec_c" in
            _)   ec_out="${ec_out}__" ;;
            /)   ec_out="${ec_out}_s" ;;
            :)   ec_out="${ec_out}_c" ;;
            '[') ec_out="${ec_out}_b" ;;
            ']') ec_out="${ec_out}_e" ;;
            @)   ec_out="${ec_out}_a" ;;
            *)   ec_out="${ec_out}${ec_c}" ;;
        esac
    done
    printf '%s' "$ec_out"
}

# build_mirror REP -- compose CANON from the parsed reference and the switches,
# escape it, apply the 128-character rule, and store the result for the docker
# pipeline. Prints nothing.
#   IR_MIRROR_TAG = final tag body (digest hex shortened only when allowed)
#   IR_MIRROR     = REP:<IR_MIRROR_TAG>
# Reads IR_DOMAIN, IR_PATH, IR_TAG, IR_DIGEST, IR_HAS_DIGEST, ir_host_switch
# and ir_digest_switch. Exits 1 through tag_too_long when 128 cannot be met.
build_mirror() {
    bm_rep=$1

    if [ "$ir_host_switch" = 1 ]; then
        bm_body=$IR_DOMAIN/$IR_PATH:$IR_TAG
    else
        bm_body=$IR_PATH:$IR_TAG
    fi

    # A digest is encoded only when the input carried '@' AND the switch is 1;
    # switch 1 without a digest appends nothing at all.
    bm_digest=''
    if [ "$IR_HAS_DIGEST" = 1 ] && [ "$ir_digest_switch" = 1 ]; then
        bm_digest="@sha256:$IR_DIGEST"
    fi

    bm_tag=$(escape_canon "$bm_body$bm_digest")
    bm_len=${#bm_tag}

    if [ "$bm_len" -gt 128 ]; then
        # The only characters that may be dropped are digest hex, and they sit
        # at the tail of the escaped CANON (hex is copied verbatim). Shrink
        # until exactly 128 but never below 12 hex chars (48 bit).
        if [ "$ir_digest_switch" != 1 ] || [ "$IR_HAS_DIGEST" != 1 ]; then
            tag_too_long "$bm_len"
        fi
        bm_need=$(( bm_len - 128 ))
        bm_hex_left=$(( ${#IR_DIGEST} - bm_need ))
        if [ "$bm_hex_left" -lt 12 ]; then
            tag_too_long "$bm_len"
        fi
        while [ "$bm_need" -gt 0 ]; do
            bm_tag=${bm_tag%?}
            bm_need=$(( bm_need - 1 ))
        done
    fi

    IR_MIRROR_TAG=$bm_tag
    IR_MIRROR=$bm_rep:$IR_MIRROR_TAG
}

# ---- docker pipelines -----------------------------------------------------

# push_image REF -- pull REF as given, retag it to IR_MIRROR, push the mirror.
# Every docker stdout is redirected to stderr so the tool's stdout carries only
# the final IMAGE / MIRROR lines. The first failing step stops the pipeline with
# its frozen message; nothing is printed to stdout on any failure.
push_image() {
    pi_ref=$1
    docker pull "$pi_ref" >&2 || pull_failed "$pi_ref"
    docker tag "$pi_ref" "$IR_MIRROR" >&2 || tag_failed "$pi_ref" "$IR_MIRROR"
    docker push "$IR_MIRROR" >&2 || push_failed "$IR_MIRROR"
    printf 'IMAGE=%s\n' "$IR_IMAGE"
    printf 'MIRROR=%s\n' "$IR_MIRROR"
}

# pull_image REF -- pull IR_MIRROR; on a miss with a configured relay host run
# the restock over ssh exactly once (stdout to stderr, exit code discarded) and
# retry the pull exactly once; then tag IR_MIRROR back to <NAME>:<TAG> and print
# the final IMAGE / MIRROR lines. No host or a still-failing retry exits 1
# through pull_failed; a failed tag exits 1 through tag_failed. Nothing reaches
# stdout except those two lines.
pull_image() {
    pi_ref=$1
    pi_mirror=$IR_MIRROR
    pi_name_tag=$IR_DOMAIN/$IR_PATH:$IR_TAG

    if ! docker pull "$pi_mirror" >&2; then
        pi_host=${DOCKER_TRANSPORT_SERVER_HOST:-}
        if [ -n "$pi_host" ]; then
            ssh "$pi_host" "sh -l -c 'irelay push $pi_ref'" >&2 || true
            docker pull "$pi_mirror" >&2 || pull_failed "$pi_mirror"
        else
            pull_failed "$pi_mirror"
        fi
    fi

    docker tag "$pi_mirror" "$pi_name_tag" >&2 || tag_failed "$pi_mirror" "$pi_name_tag"
    printf 'IMAGE=%s\n' "$IR_IMAGE"
    printf 'MIRROR=%s\n' "$IR_MIRROR"
}

# ---- entry point ----------------------------------------------------------

main() {
    # Frozen validation order; the first failure wins and nothing below runs:
    #   1 argument count / subcommand, 2 HOST switch, 3 DIGEST switch,
    #   4 DOCKER_MIRROR_REP presence, 5 DOCKER_MIRROR_REP syntax,
    #   6 REF parse, 7 encoded length (build_mirror).
    # Only push/pull/--check/config are subcommands; -h/--help land in the
    # unknown-subcommand branch, while `push -h` reaches the parser as an
    # invalid reference. --check takes no REF and stops after step 5.
    IR_SELF=$0
    if [ ! -f "$IR_SELF" ]; then
        IR_SELF=$(command -v "$IR_SELF" 2>/dev/null) || IR_SELF=$0
    fi

    if [ "$#" -lt 1 ]; then usage_error; fi
    ir_sub=$1
    shift
    case "$ir_sub" in
        config)
            config_dispatch "$@"
            exit 0
            ;;
        push|pull)
            if [ "$#" -ne 1 ]; then usage_error; fi
            ;;
        --check)
            if [ "$#" -ne 0 ]; then usage_error; fi
            ;;
        *) usage_error ;;
    esac

    # Resolve settings (environment > config file > default) before any
    # switch/REP validation so config values go through the same checks.
    load_config
    if [ -z "${DOCKER_MIRROR_REP:-}" ]; then DOCKER_MIRROR_REP=$cfg_rep; fi
    if [ -z "${DOCKER_TRANSPORT_SERVER_HOST:-}" ]; then DOCKER_TRANSPORT_SERVER_HOST=$cfg_host; fi
    if [ -z "${DOCKER_MIRROR_TAG_INCLUDE_HOST:-}" ]; then DOCKER_MIRROR_TAG_INCLUDE_HOST=$cfg_hsh; fi
    if [ -z "${DOCKER_MIRROR_TAG_INCLUDE_DIGEST:-}" ]; then DOCKER_MIRROR_TAG_INCLUDE_DIGEST=$cfg_hdg; fi

    ir_host_switch=${DOCKER_MIRROR_TAG_INCLUDE_HOST:-}
    case "$ir_host_switch" in
        ''|0) ir_host_switch=0 ;;
        1) : ;;
        *) invalid_switch DOCKER_MIRROR_TAG_INCLUDE_HOST "$ir_host_switch" ;;
    esac
    ir_digest_switch=${DOCKER_MIRROR_TAG_INCLUDE_DIGEST:-}
    case "$ir_digest_switch" in
        ''|0) ir_digest_switch=0 ;;
        1) : ;;
        *) invalid_switch DOCKER_MIRROR_TAG_INCLUDE_DIGEST "$ir_digest_switch" ;;
    esac

    validate_rep "${DOCKER_MIRROR_REP:-}"

    # --check resolves env+config exactly like push/pull, validates both
    # switches and the REP grammar, then stops: no REF, no docker.
    if [ "$ir_sub" = --check ]; then
        printf 'OK\n'
        exit 0
    fi

    parse_ref "$1"
    build_mirror "$IR_REP"

    case "$ir_sub" in
        push) push_image "$1" ;;
        pull) pull_image "$1" ;;
    esac
    exit 0
}

main "$@"
