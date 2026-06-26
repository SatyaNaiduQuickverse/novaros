#!/bin/bash
# Dashboard PKI generator (SEC B2) — mTLS for the browser dashboard.
#
# Creates a per-device dashboard CA + :8444-terminator server cert + an operator
# browser client cert (PKCS#12) under /etc/drone/dash. P-384 / SHA-384
# (CNSA-classical). This CA is SEPARATE from the Nova Fibre CA (machine control
# plane, key on the ground): it secures human/browser access and its key lives
# on the drone (0600). Fleet provisioning runs this once per device.
#
# Usage:  sudo DASH_SANS="IP:100.81.21.121,IP:192.168.1.55,..." bash mk_dashboard_pki.sh
# (DASH_SANS optional; sensible default below. Re-running regenerates the PKI.)
set -euo pipefail
D=${DASH_DIR:-/etc/drone/dash}
SANS=${DASH_SANS:-IP:100.81.21.121,IP:192.168.1.55,IP:192.168.50.10,IP:127.0.0.1,DNS:raspberrypi,DNS:novadrone-dashboard}
mkdir -p "$D"; cd "$D"; umask 077

openssl ecparam -name secp384r1 -genkey -noout -out ca.key
openssl req -x509 -new -key ca.key -sha384 -days 3650 -out ca.crt -subj "/O=Nova/CN=Nova Dashboard CA"

openssl ecparam -name secp384r1 -genkey -noout -out server.key
openssl req -new -key server.key -sha384 -out server.csr -subj "/O=Nova/CN=novadrone-dashboard"
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -sha384 \
    -days 825 -out server.crt -extfile <(printf 'subjectAltName=%s\n' "$SANS")

openssl ecparam -name secp384r1 -genkey -noout -out client.key
openssl req -new -key client.key -sha384 -out client.csr -subj "/O=Nova/CN=nova-operator"
openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -sha384 -days 825 -out client.crt
P12PASS=$(openssl rand -hex 12)
openssl pkcs12 -export -inkey client.key -in client.crt -certfile ca.crt \
    -name "Nova Operator (drone dashboard)" -out operator.p12 -passout "pass:$P12PASS"
printf '%s\n' "$P12PASS" > operator.p12.pass

chmod 600 ca.key server.key client.key operator.p12 operator.p12.pass
chmod 644 ca.crt server.crt client.crt
rm -f ./*.csr
echo "[dash-pki] $D ready. Import operator.p12 (passphrase in operator.p12.pass) into the browser."
openssl verify -CAfile ca.crt server.crt
openssl verify -CAfile ca.crt client.crt
