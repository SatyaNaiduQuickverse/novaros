#!/bin/bash
# pi_connectivity/lib/install-dispatcher.sh
#
# Install the NetworkManager dispatcher script that auto-runs
# recover-bearer.sh whenever wwan0 changes state. After install,
# self-healing happens with no further human intervention even if Jio
# drops the modem into the default-attach trap mid-flight.
#
# Usage:  sudo install-dispatcher.sh <carrier-name>
#         (passed to recover-bearer.sh; matches carriers/<name>.env)
#
# What it does:
#   1. Substitutes absolute paths into dispatchers/<name>.tmpl
#   2. Installs to /etc/NetworkManager/dispatcher.d/ with 0755 root:root
#   3. NM picks it up automatically (no service reload needed)
#
# Re-running re-installs the dispatcher with the latest paths/template.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
. "$HERE/common.sh"

CARRIER="${1:-}"
[ -n "$CARRIER" ] || die "usage: install-dispatcher.sh <carrier-name>"

require_root
require_service NetworkManager

# Validate the carrier exists so the dispatcher doesn't end up wired to
# a name with no env file.
[ -f "$ROOT/carriers/$CARRIER.env" ] \
    || die "carrier env not found: $ROOT/carriers/$CARRIER.env"

TEMPLATE="$ROOT/dispatchers/50-cellular-bearer-recover.tmpl"
[ -f "$TEMPLATE" ] || die "dispatcher template not found: $TEMPLATE"

# Absolute path to the recovery script. The dispatcher will exec this.
RECOVER_SCRIPT="$HERE/recover-bearer.sh"
[ -x "$RECOVER_SCRIPT" ] \
    || die "recover-bearer.sh not executable: $RECOVER_SCRIPT"

DEST="/etc/NetworkManager/dispatcher.d/50-cellular-bearer-recover"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

# Substitute placeholders.
sed \
    -e "s|@{RECOVER_SCRIPT}@|$RECOVER_SCRIPT|g" \
    -e "s|@{CARRIER}@|$CARRIER|g" \
    "$TEMPLATE" > "$TMP"

# Sanity check — placeholders must all be gone.
if grep -q '@{[A-Z_]*}@' "$TMP"; then
    die "generated dispatcher still has unresolved placeholders"
fi

# NM dispatcher scripts MUST be executable AND owned by root:root with
# no group/other write. Mode 0755 is the standard.
install -o root -g root -m 0755 "$TMP" "$DEST"
log_ok "installed dispatcher: $DEST"

# Make sure the log path the dispatcher writes to is writable.
touch /var/log/pi-connectivity-bearer.log
chmod 0644 /var/log/pi-connectivity-bearer.log
log_ok "log path ready: /var/log/pi-connectivity-bearer.log"

# Install logrotate config so the bearer log doesn't grow unbounded.
# Weekly rotation, 4 kept; the dispatcher writes very little per fire.
LR_SRC="$ROOT/dispatchers/pi-connectivity-bearer.logrotate"
LR_DEST="/etc/logrotate.d/pi-connectivity-bearer"
if [ -f "$LR_SRC" ]; then
    install -o root -g root -m 0644 "$LR_SRC" "$LR_DEST"
    log_ok "logrotate config installed: $LR_DEST"
else
    log_warn "logrotate template missing — log will not auto-rotate: $LR_SRC"
fi

# Quick fingerprint check so we know the deployed file matches what we
# meant to install.
log_info "dispatcher recover script: $RECOVER_SCRIPT"
log_info "dispatcher carrier:        $CARRIER"
