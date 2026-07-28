#!/bin/bash
# cli/lib/common.sh — shared helpers for the `nova` CLI.
#
# Conventions (per clig.dev, validated by deep-research):
#   • stdout = data the user might pipe;  stderr = human messaging + errors
#   • exit 0 = success/healthy;  non-zero = failure (see NOVA_EX_* below)
#   • --quiet suppresses non-essential messaging;  --json emits machine output
#   • every error message names the EXACT remediation command
#
# This file is sourced by bin/nova and every cmd/*.sh. It defines NO behaviour
# of its own beyond helpers — the CLI is a control plane over existing tools.

# Exit-code map (mapped codes, not just 0/1).
NOVA_EX_OK=0          # success / healthy
NOVA_EX_FAIL=1        # a critical check failed / action failed
NOVA_EX_USAGE=2       # bad invocation (unknown command/flag)
NOVA_EX_UNAVAIL=3     # a required dependency/endpoint unavailable

# Globals set by bin/nova from global flags.
: "${NOVA_QUIET:=0}"   # --quiet
: "${NOVA_JSON:=0}"    # --json
: "${NOVA_DRYRUN:=0}"  # --dry-run
: "${NOVA_YES:=0}"     # --yes (skip confirmation prompts)

# drone-control FastAPI base + a sane default request timeout.
NOVA_DRONE_URL="${NOVA_DRONE_URL:-http://localhost:8080}"
NOVA_HTTP_TIMEOUT="${NOVA_HTTP_TIMEOUT:-15}"

# Colours only on a TTY and only when not in --json mode.
# Use ANSI-C quoting ($'...') so these hold REAL escape bytes — they then render
# whether used in a printf format OR passed as an argument (e.g. via say()).
# Plain "\033..." only renders in a format string, which is how raw \033[...]
# leaked into the summary line.
if [ -t 2 ] && [ "${NOVA_JSON:-0}" != 1 ]; then
    C_G=$'\033[0;32m'; C_Y=$'\033[1;33m'; C_R=$'\033[0;31m'; C_B=$'\033[0;34m'; C_C=$'\033[1;36m'; C_N=$'\033[0m'
else C_G=""; C_Y=""; C_R=""; C_B=""; C_C=""; C_N=""; fi

# Messaging → stderr (so stdout stays clean for data/--json).
say(){  [ "$NOVA_QUIET" = 1 ] || printf '%s\n' "$*" >&2; }
ok(){   [ "$NOVA_QUIET" = 1 ] || printf "${C_G}[ OK ]${C_N} %s\n" "$*" >&2; }
warn(){ [ "$NOVA_QUIET" = 1 ] || printf "${C_Y}[WARN]${C_N} %s\n" "$*" >&2; }
err(){  printf "${C_R}[FAIL]${C_N} %s\n" "$*" >&2; }            # errors always shown
hdr(){  [ "$NOVA_QUIET" = 1 ] || printf "\n${C_B}── %s ──${C_N}\n" "$*" >&2; }
# A remediation hint — the "say what to do next" principle.
fix_hint(){ [ "$NOVA_QUIET" = 1 ] || printf "       ${C_C}→ fix:${C_N} %s\n" "$*" >&2; }

# Data → stdout.
out(){ printf '%s\n' "$*"; }

# REPO root (cli/ is one level under it).
nova_repo(){ cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd; }

# Fetch a JSON endpoint and evaluate a python expression against parsed dict d.
# Empty string on any failure. No jq dependency.
jget(){ # $1=url  $2=python-expr
    curl -s -m 4 "$1" 2>/dev/null | python3 -c "
import sys,json
try: d=json.load(sys.stdin)
except Exception: sys.exit(1)
try: print($2)
except Exception: sys.exit(1)
" 2>/dev/null
}

# HTTP status code of a URL (for liveness probes).
http_code(){ curl -s -m 4 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null; }

# Is a container running? prints running|<status>|absent
container_state(){ local s; s=$(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null); printf '%s' "${s:-absent}"; }

# Service presence that is transport-agnostic: a service may run NATIVELY as a
# systemd unit (<name>.service, e.g. the native ELRS bridge) OR as a Docker
# container of the same base name. Prints running|<status>|absent. Native wins.
svc_state(){ # $1 = name (unit base == container name)
    if systemctl is-active --quiet "$1.service" 2>/dev/null; then echo running; return; fi
    container_state "$1"
}

# Restart a service whether it is native (systemd) or Docker, honouring --dry-run.
svc_restart(){ # $1 = name
    if systemctl cat "$1.service" >/dev/null 2>&1; then run sudo systemctl restart "$1.service"
    else run docker restart "$1"; fi
}

# Run a (mutating) command, honouring --dry-run. The dry-run notice goes to the
# controlling terminal (/dev/tty) so a caller's `>/dev/null 2>&1` on the real
# command can't swallow it; falls back to stderr when there is no tty.
run(){ # "$@" = command
    if [ "$NOVA_DRYRUN" = 1 ]; then
        { printf "${C_C}[dry-run]${C_N} %s\n" "$*" >/dev/tty; } 2>/dev/null \
          || printf "[dry-run] %s\n" "$*" >&2
        return 0
    fi
    "$@"
}

# Detect a peripheral from a NOVA_PERIPHERALS registry row. Single source of
# truth used by both `doctor` and `hw` so detection never drifts.
# Row schema:  key|kind|<sig...>|enable_hint|fix_hint
#   sigs = all fields after kind except the last two (enable_hint, fix_hint)
# Sets globals: PD_KEY PD_KIND PD_STATUS(found|missing) PD_DETAIL PD_ENABLE PD_FIX
periph_detect(){ # $1 = registry row
    local row="$1" rest
    IFS='|' read -r PD_KEY PD_KIND rest <<<"$row"
    PD_ENABLE=$(printf '%s' "$rest" | awk -F'|' '{print $(NF-1)}')
    PD_FIX=$(printf '%s' "$rest"   | awk -F'|' '{print $NF}')
    local alts; alts=$(printf '%s' "$rest" | awk -F'|' '{for(i=1;i<=NF-2;i++) printf (i>1?"|":"") $i}')
    local f
    case "$PD_KIND" in
        serial)  f=$(ls /dev/serial/by-id/ 2>/dev/null | grep -iE "$alts" | head -1)
                 if [ -n "$f" ]; then PD_STATUS=found; PD_DETAIL="$f"; else PD_STATUS=missing; PD_DETAIL="not on USB"; fi ;;
        v4l)     f=$(ls /dev/v4l/by-id/ 2>/dev/null | grep -iE "$alts" | head -1)
                 if [ -n "$f" ]; then PD_STATUS=found; PD_DETAIL="$f"; else PD_STATUS=missing; PD_DETAIL="camera not found"; fi ;;
        devnode) local node; node=$(printf '%s' "$rest" | awk -F'|' '{print $1}')
                 if [ -e "$node" ]; then PD_STATUS=found; PD_DETAIL="$node present"; else PD_STATUS=missing; PD_DETAIL="$node absent"; fi ;;
        mmcli)   if command -v mmcli >/dev/null && mmcli -L 2>/dev/null | grep -q '/Modem/'; then
                     local midx mstate mreason
                     midx=$(mmcli -L 2>/dev/null | grep -oE '/Modem/[0-9]+' | grep -oE '[0-9]+$' | head -1)
                     mstate=$(mmcli -m "$midx" 2>/dev/null  | sed -E 's/\x1b\[[0-9;]*m//g' | awk -F': *' '/[[:space:]]state:/{print $2; exit}')
                     mreason=$(mmcli -m "$midx" 2>/dev/null | sed -E 's/\x1b\[[0-9;]*m//g' | awk -F': *' '/failed reason:/{print $2; exit}')
                     if [ -n "$mreason" ]; then PD_STATUS=degraded; PD_DETAIL="present but ${mstate:-failed} ($mreason)"
                     else PD_STATUS=found; PD_DETAIL="modem ${mstate:-registered}"; fi
                 else PD_STATUS=missing; PD_DETAIL="no modem"; fi ;;
        drm)     if ls /sys/class/drm/ 2>/dev/null | grep -q 'Composite'; then PD_STATUS=found; PD_DETAIL="composite connector present"; else PD_STATUS=missing; PD_DETAIL="composite not active"; fi ;;
        *)       PD_STATUS=missing; PD_DETAIL="unknown kind" ;;
    esac
    return 0
}

# Confirm a dangerous, hard-to-reverse action. Returns 0 to proceed.
#   --dry-run  → never proceeds with the real action; notes the prompt
#   --yes/-y   → auto-confirm (for scripted/headless use; opt-in)
#   no TTY and no --yes → refuse (won't arm a drone from a blind pipe)
confirm(){ # $1 = human prompt
    [ "$NOVA_DRYRUN" = 1 ] && { say "[dry-run] would confirm: $1"; return 0; }
    [ "$NOVA_YES" = 1 ] && { say "(--yes) $1"; return 0; }
    # Probe for a usable controlling terminal by actually opening it on fd 3
    # ([ -r /dev/tty ] passes on perm bits even when there's no tty to open).
    if { exec 3<>/dev/tty; } 2>/dev/null; then
        local ans
        printf "${C_Y}%s${C_N} [y/N] " "$1" >&3
        read -r ans <&3 || { exec 3>&-; return 1; }
        exec 3>&-
        case "$ans" in y|Y|yes|YES|Yes) return 0 ;; *) return 1 ;; esac
    fi
    err "refusing — needs confirmation but no TTY (re-run with --yes if you really mean it): $1"
    return 1
}

# POST to the drone-control API, honouring --dry-run. Echoes the raw body.
post_json(){ # $1 = url   $2 = json body (optional)
    if [ "$NOVA_DRYRUN" = 1 ]; then
        { printf "${C_C}[dry-run]${C_N} POST %s %s\n" "$1" "${2:-}" >/dev/tty; } 2>/dev/null \
          || printf "[dry-run] POST %s %s\n" "$1" "${2:-}" >&2
        return 0
    fi
    if [ -n "${2:-}" ]; then
        curl -s -m "$NOVA_HTTP_TIMEOUT" -X POST -H 'Content-Type: application/json' -d "$2" "$1" 2>/dev/null
    else
        curl -s -m "$NOVA_HTTP_TIMEOUT" -X POST "$1" 2>/dev/null
    fi
}

# Parse + report a {success,message} API response. Returns 0 on success.
report_result(){ # $1 = raw response body
    [ "$NOVA_DRYRUN" = 1 ] && return 0
    local raw="$1" ok msg
    if [ -z "$raw" ]; then err "no response from drone-control (down? → 'nova doctor')"; return 1; fi
    ok=$(printf '%s' "$raw"  | python3 -c "import sys,json;print(json.load(sys.stdin).get('success'))" 2>/dev/null)
    msg=$(printf '%s' "$raw" | python3 -c "import sys,json;print(json.load(sys.stdin).get('message',''))" 2>/dev/null)
    if [ "$ok" = True ]; then ok "${msg:-ok}"; return 0
    else err "${msg:-unexpected response: $raw}"; return 1; fi
}
