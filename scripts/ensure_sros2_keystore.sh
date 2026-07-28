#!/bin/bash
# ensure_sros2_keystore.sh — guarantee a valid SROS2 runtime keystore exists
# before the drone-control container starts under ROS_SECURITY_STRATEGY=Enforce.
#
# THE PROBLEM THIS SOLVES: ros2/docker-compose.yml runs Enforce and mounts
# /etc/drone/sros2 read-only. On a fresh drone that directory is empty, so
# mavros/telemetry fail DDS auth, the entrypoint tears down, and drone-control
# restart-loops SILENTLY. This script turns that silent failure into either
# (a) a delivered keystore, or (b) a loud, actionable provisioning error.
#
# FLEET MODEL: the DDS graph is loopback-only (ROS_LOCALHOST_ONLY), so the
# runtime keystore (enclave identity + signed governance/permissions + CA public
# certs — NO CA private key) is a per-fleet artifact, produced ONCE from a stable
# reference unit via scripts/mk_sros2_keystore.sh, and delivered to each drone by
# the golden image or a provisioning payload. It is NEVER committed to git
# (contains a private key) and the CA private key stays OFFLINE.
#
# Behaviour:
#   - keystore already valid   -> OK (idempotent, no change)
#   - NOVA_SROS2_SRC set        -> deliver (copy) that keystore into place, verify
#   - otherwise, keystore bad   -> FAIL LOUDLY with guidance (non-zero exit)
#
# Usage:
#   sudo ./scripts/ensure_sros2_keystore.sh
#   sudo NOVA_SROS2_SRC=/mnt/provision/sros2/keystore ./scripts/ensure_sros2_keystore.sh
#   SROS2_ROOT=/tmp/test/sros2 ./scripts/ensure_sros2_keystore.sh   # staging test

set -u

if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; B="\033[0;34m"; N="\033[0m"
else G=""; Y=""; R=""; B=""; N=""; fi
ok(){ printf "${G}[ OK ]${N} %s\n" "$*"; }
warn(){ printf "${Y}[WARN]${N} %s\n" "$*"; }
err(){ printf "${R}[FAIL]${N} %s\n" "$*" >&2; }
step(){ printf "\n${B}── %s ──${N}\n" "$*"; }

SROS2_ROOT="${SROS2_ROOT:-/etc/drone/sros2}"
KS="$SROS2_ROOT/keystore"

# Files the Enforce runtime requires (the single "/" enclave + CA public certs).
REQUIRED=(
    "enclaves/cert.pem" "enclaves/key.pem"
    "enclaves/governance.p7s" "enclaves/permissions.p7s"
    "enclaves/identity_ca.cert.pem" "enclaves/permissions_ca.cert.pem"
    "public/identity_ca.cert.pem" "public/permissions_ca.cert.pem"
)

validate(){ # validate <keystore-dir> ; returns 0 if complete + coherent
    local ks="$1" f
    for f in "${REQUIRED[@]}"; do
        [ -s "$ks/$f" ] || { warn "missing/empty: $f"; return 1; }
    done
    # CA private key must NOT be present in a runtime keystore (it lives offline).
    if [ -e "$ks/private" ]; then warn "runtime keystore contains a private/ CA dir — should be offline"; fi
    # identity cert must be currently valid (not expired / not-yet-valid).
    if command -v openssl >/dev/null 2>&1; then
        openssl x509 -in "$ks/enclaves/cert.pem" -checkend 0 -noout 2>/dev/null \
            || { warn "enclave cert.pem is expired or unreadable"; return 1; }
        # cert and key must be a matching pair (compare public keys).
        local cpk kpk
        cpk=$(openssl x509 -in "$ks/enclaves/cert.pem" -pubkey -noout 2>/dev/null | openssl md5 2>/dev/null)
        kpk=$(openssl pkey -in "$ks/enclaves/key.pem" -pubout 2>/dev/null | openssl md5 2>/dev/null)
        if [ -n "$cpk" ] && [ "$cpk" != "$kpk" ]; then warn "enclave cert/key do not match"; return 1; fi
    fi
    return 0
}

step "checking SROS2 runtime keystore at $KS"
if validate "$KS"; then
    ok "keystore present and coherent (cert valid, cert/key match, all artifacts present)"
    # tighten perms defensively (idempotent)
    [ "$(id -u)" = "0" ] && { chown -R root:root "$SROS2_ROOT" 2>/dev/null; chmod -R go-rwx "$SROS2_ROOT" 2>/dev/null; }
    ok "SROS2 keystore ready for Enforce"
    exit 0
fi

warn "keystore at $KS is missing or incomplete"

# Delivery path: copy a provided fleet keystore into place.
SRC="${NOVA_SROS2_SRC:-}"
if [ -n "$SRC" ]; then
    step "delivering keystore from $SRC"
    if ! validate "$SRC"; then err "source keystore $SRC is itself invalid — refusing to deliver"; exit 2; fi
    mkdir -p "$KS"
    cp -a "$SRC/." "$KS/"
    if validate "$KS"; then
        [ "$(id -u)" = "0" ] && { chown -R root:root "$SROS2_ROOT"; chmod -R go-rwx "$SROS2_ROOT"; }
        ok "delivered + validated keystore into $KS"
        exit 0
    else
        err "delivery completed but validation still fails"; exit 2
    fi
fi

# No source, no valid keystore → fail LOUD (this is the whole point: no silent loop).
err "No valid SROS2 keystore and no NOVA_SROS2_SRC to deliver one."
err "drone-control runs Enforce and WILL restart-loop without this. To fix, either:"
err "  1) Bake the fleet keystore into the image at $KS, or"
err "  2) Re-run with NOVA_SROS2_SRC=<path-to-fleet-keystore>, or"
err "  3) Generate one on a unit with a stable ROS graph:"
err "       docker exec drone-control bash -c 'source /opt/ros/humble/setup.bash && \\"
err "         bash /ros2_ws/.../mk_sros2_keystore.sh'   (see scripts/mk_sros2_keystore.sh)"
err "  (Do NOT weaken Enforce to work around this — that removes DDS auth.)"
exit 1
