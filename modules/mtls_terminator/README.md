# mTLS terminator — drone control API over mutual-TLS (Phase 2B-#3)

Closes finding **C4** (the `:8080` control API was plaintext, protected only by
the tailnet). A `socat` mutual-TLS terminator presents the drone **server cert**
and **requires + verifies a client cert** signed by the per-deployment CA, then
forwards decrypted HTTP to the untouched plain API on `127.0.0.1:8080`.

Why a proxy (not in-app TLS): running a second uvicorn TLS port inside
`api_gateway` would re-run drone-control's startup → duplicate ROS/MAVROS/camera
singletons. The proxy leaves drone-control 100% unchanged.

## Certs (provisioned during 2B-#3, CA key stays on the groundpi)
`/etc/drone/tls/` : `ca.crt` (trust anchor), `server.crt` (CN=novadrone-control,
SAN: 100.81.21.121 / 192.168.50.10 / 192.168.1.55 / 127.0.0.1 / raspberrypi),
`server.key` (0600 root).

## Gating / cutover / rollback
OFF by default (`DRONE_MTLS=0` → idle; plain `:8080` is the only surface). This
is a **separate compose**, not part of `make up`.

```bash
# coordinated cutover (with the groundpi forwarder + apps moving to https:8443):
cd modules/mtls_terminator && DRONE_MTLS=1 docker compose up -d
# rollback:
cd modules/mtls_terminator && docker compose down
```

## Validated (2026-06-23)
- WITHOUT client cert / wrong-CA / self-signed → **rejected at the TLS handshake**
  (connection fails, not a 401).
- WITH a CA-signed client cert → 200 across the API (groundpi ran the full matrix:
  7 GETs, 20/20 stable, server-pinning holds).
- plain `:8080` unaffected.
