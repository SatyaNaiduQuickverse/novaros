#!/bin/bash
# Dashboard PKI (SEC B2) — mTLS for the browser dashboard, PER-DEVICE certs.
#
# The dashboard (:5000 via mTLS :8444) is for ANY device that holds a key. Each
# device gets its OWN client cert signed by a per-device dashboard CA; the
# terminator accepts any cert chaining to that CA (no single-CN pin), so adding a
# device = issue a cert, no server change. P-384 / SHA-384 (CNSA-classical). This
# CA's key lives on the drone (human/browser access) — separate from the Nova
# Fibre CA (machine control plane, key on the ground).
#
# Usage (run as root):
#   mk_dashboard_pki.sh init                 # create CA + :8444 server cert (idempotent)
#   mk_dashboard_pki.sh issue <device> [days]# per-device browser cert + .p12 (default 365)
#   mk_dashboard_pki.sh                       # back-compat: init + issue "operator" (825d)
#
# Revocation note: socat (the terminator) cannot enforce a CRL. To revoke a
# device, either (a) issue SHORT-lived certs and let them expire, or (b) rotate
# the dashboard CA + re-issue, or (c) front :8444 with nginx/stunnel for real
# CRL/OCSP (durable path). Prefer short-lived per-device certs operationally.
set -euo pipefail
D=${DASH_DIR:-/etc/drone/dash}
# Auto-detect this unit's reachable addresses so fresh drones get correct SANs
# without editing tracked source (was hardcoded to drone #1's IPs). Override the
# whole list with DASH_SANS=... if needed.
_auto_sans() {
  local s="IP:127.0.0.1" ts locals host
  ts=$(tailscale ip -4 2>/dev/null | head -1); [ -n "$ts" ] && s="$s,IP:$ts"
  locals=$(hostname -I 2>/dev/null); for ip in $locals; do case "$ip" in *.*) s="$s,IP:$ip";; esac; done
  host=$(hostname 2>/dev/null || echo raspberrypi); s="$s,DNS:$host,DNS:novadrone-dashboard"
  printf '%s' "$s"
}
SANS=${DASH_SANS:-$(_auto_sans)}

init_ca_server() {
  mkdir -p "$D"; cd "$D"; umask 077
  if [ ! -f ca.key ]; then
    openssl ecparam -name secp384r1 -genkey -noout -out ca.key
    openssl req -x509 -new -key ca.key -sha384 -days 3650 -out ca.crt -subj "/O=Nova/CN=Nova Dashboard CA"
    chmod 600 ca.key; chmod 644 ca.crt
    echo "[dash-pki] created dashboard CA"
  else
    echo "[dash-pki] dashboard CA exists — keeping it (existing device certs stay valid)"
  fi
  openssl ecparam -name secp384r1 -genkey -noout -out server.key
  openssl req -new -key server.key -sha384 -out server.csr -subj "/O=Nova/CN=novadrone-dashboard"
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -sha384 \
      -days 825 -out server.crt -extfile <(printf 'subjectAltName=%s\n' "$SANS")
  chmod 600 server.key; chmod 644 server.crt; rm -f server.csr
  echo "[dash-pki] server cert ready ($D/server.crt)"
}

issue_device() {
  name=$1; days=${2:-365}; cd "$D"; umask 077
  [ -f ca.key ] || { echo "[dash-pki] run 'init' first"; exit 1; }
  openssl ecparam -name secp384r1 -genkey -noout -out "dev-$name.key"
  openssl req -new -key "dev-$name.key" -sha384 -out "dev-$name.csr" -subj "/O=Nova/CN=$name"
  openssl x509 -req -in "dev-$name.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -sha384 \
      -days "$days" -out "dev-$name.crt"
  pass=$(openssl rand -hex 12)
  openssl pkcs12 -export -inkey "dev-$name.key" -in "dev-$name.crt" -certfile ca.crt \
      -name "Nova device: $name" -out "dev-$name.p12" -passout "pass:$pass"
  printf '%s\n' "$pass" > "dev-$name.p12.pass"
  chmod 600 "dev-$name.key" "dev-$name.p12" "dev-$name.p12.pass"; chmod 644 "dev-$name.crt"
  rm -f "dev-$name.csr"
  echo "[dash-pki] issued device '$name' -> $D/dev-$name.p12 (passphrase in dev-$name.p12.pass), valid ${days}d"
}

case "${1:-default}" in
  init)    init_ca_server ;;
  issue)   issue_device "${2:?device name}" "${3:-365}" ;;
  default) init_ca_server; issue_device operator 825 ;;
  *) echo "usage: $0 [init | issue <device> [days]]"; exit 1 ;;
esac
