# Shared shell helpers for pi_connectivity scripts.
# Source this from any script under pi_connectivity/. Pure bash, no
# external dependencies beyond coreutils + NetworkManager / ModemManager.

# Colors — only enabled when stdout is a TTY, so logs piped to a file are
# plain text.
if [ -t 1 ]; then
    _C_GREEN="\033[0;32m"
    _C_RED="\033[0;31m"
    _C_YELLOW="\033[1;33m"
    _C_BLUE="\033[0;34m"
    _C_RESET="\033[0m"
else
    _C_GREEN=""; _C_RED=""; _C_YELLOW=""; _C_BLUE=""; _C_RESET=""
fi

log_info()    { printf "${_C_BLUE}[INFO]${_C_RESET}  %s\n"  "$*"; }
log_ok()      { printf "${_C_GREEN}[ OK ]${_C_RESET}  %s\n" "$*"; }
log_warn()    { printf "${_C_YELLOW}[WARN]${_C_RESET}  %s\n" "$*"; }
log_error()   { printf "${_C_RED}[FAIL]${_C_RESET}  %s\n"   "$*" >&2; }
log_step()    { printf "\n${_C_BLUE}── %s ──${_C_RESET}\n" "$*"; }

# Fail loudly with context.
die() {
    log_error "$*"
    exit 1
}

# Run a command and require success.
require() {
    "$@" || die "command failed: $*"
}

# Confirm we're root (most operations need it). Pass --soft to just warn.
require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        if [ "${1:-}" = "--soft" ]; then
            log_warn "not running as root — some operations may fail"
            return 0
        fi
        die "this script must run as root (use sudo)"
    fi
}

# Require a binary on PATH.
require_bin() {
    command -v "$1" >/dev/null 2>&1 || die "required binary missing: $1"
}

# Require a systemd service to be active.
require_service() {
    local svc="$1"
    if ! systemctl is-active --quiet "$svc"; then
        die "required service not active: $svc"
    fi
}

# Source a carrier env file with sanity checks.
load_carrier_env() {
    local env_file="$1"
    [ -f "$env_file" ] || die "carrier env file not found: $env_file"
    # shellcheck disable=SC1090
    . "$env_file"
    [ -n "${CARRIER_NAME:-}" ]   || die "$env_file: CARRIER_NAME is required"
    [ -n "${CONNECTION_ID:-}" ]  || die "$env_file: CONNECTION_ID is required"
    [ -n "${APN:-}" ]            || die "$env_file: APN is required"
    [ -n "${ROUTE_METRIC:-}" ]   || die "$env_file: ROUTE_METRIC is required"
}

# Get the value of an NM connection field. Returns empty string if missing.
nm_get() {
    local conn="$1" field="$2"
    nmcli -t -g "$field" connection show "$conn" 2>/dev/null
}

# Where this script lives, useful for relative path resolution.
pi_conn_root() {
    # Resolve the calling script's directory, then go up to pi_connectivity/.
    local self
    self="$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd)"
    # If we were sourced from lib/, root is one level up. Otherwise we're
    # already at the root.
    if [ "$(basename "$self")" = "lib" ] || [ "$(basename "$self")" = "tests" ]; then
        dirname "$self"
    else
        printf "%s" "$self"
    fi
}
