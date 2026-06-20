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

# Colours only on a TTY and only when not in --json mode.
if [ -t 2 ] && [ "${NOVA_JSON:-0}" != 1 ]; then
    C_G="\033[0;32m"; C_Y="\033[1;33m"; C_R="\033[0;31m"; C_B="\033[0;34m"; C_C="\033[1;36m"; C_N="\033[0m"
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
container_state(){ docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null || echo absent; }

# Run a (mutating) command, honouring --dry-run.
run(){ # "$@" = command
    if [ "$NOVA_DRYRUN" = 1 ]; then printf "${C_C}[dry-run]${C_N} %s\n" "$*" >&2; return 0; fi
    "$@"
}
