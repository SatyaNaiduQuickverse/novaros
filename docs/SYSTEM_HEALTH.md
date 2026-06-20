# System Health Check

`scripts/system_health.sh` — a one-shot health check for the whole NovaROS
drone stack. Run it before a flight, or on a `watch` loop as a live monitor.
It verifies the complete control + telemetry chain in a single pass and exits
non-zero if anything critical is down.

## Run it

```bash
./scripts/system_health.sh            # full human-readable report
./scripts/system_health.sh --quiet    # summary line + failures only
watch -n2 ./scripts/system_health.sh  # live monitor (refresh 2s)
```

**Exit code:** `0` if every critical check passes, `1` if any critical check
FAILs. WARN items (e.g. a marginal RF link) are advisories and do **not** fail
the exit. Dependencies: bash, curl, python3 (no `jq` needed).

## What it checks

| Section | What it verifies | Source |
|---------|------------------|--------|
| **containers** | all 5 stack containers are `running` | `docker inspect` |
| **flight controller** | FC connected to MAVROS, with mode + armed state | `:8080/telemetry` |
| **ELRS uplink** | ESP serial up, `bad_sync=0`, uplink LQ / RSSI / rate, RC channels fresh | `:5003/state` |
| **ELRS downlink** | drone Tx is being fed (`bytes_out` climbing) | `:5003/stats` |
| **translator** | CRSF→MAVROS bridge healthy, link ages fresh | `:5004/healthz` |
| **internet control** | web dashboard up locally **and** over Tailscale, proxy reaches FC | `:5000`, `100.81.21.121:5000` |
| **USB devices** | ESP bridge and FC both enumerated on USB | `/dev/serial/by-id/` |

Containers checked: `drone-control`, `drone-bridge`, `elrs-telemetry`,
`elrs-producers`, `web-control`.

## Severity

- **PASS** — subsystem healthy.
- **WARN** — operational but degraded (advisory; does not fail the run).
  Examples: uplink LQ below 60 % (thin margin), RC channels stale, web not
  reachable over Tailscale, downlink feed stalled.
- **FAIL** — critical. Examples: a container down, FC not connected / not on
  USB, ESP serial offline, uplink LQ below 15 % (link down), web dashboard
  down.

RF link-quality thresholds (top of the script, tune as needed):
`LQ_WARN=60`, `LQ_FAIL=15` (ExpressLRS uplink LQ %).

## Example — healthy

```
════ 16 PASS · 0 WARN · 0 FAIL ════
SYSTEM HEALTHY
```

## Example — only the Pi powered (FC + RF disconnected)

```
── flight controller ──
  [FAIL] drone-control API not responding
── ELRS uplink ──
  [FAIL] uplink LQ=0% (link down) rssi=0/0 hz=0.0
── USB devices ──
  [FAIL] FC NOT on USB
════ 11 PASS · 3 WARN · 3 FAIL ════
UNHEALTHY — 3 critical failure(s)
```

This is the expected output when peripherals are unplugged — the containers,
ESP, and web dashboard still pass; the FC and RF link fail. Reconnect the FC
and modules (and have the ground transmit) and it returns to HEALTHY.

## Notes

- The **internet-control** rows are the safety-backup path
  (`http://100.81.21.121:5000` over Tailscale). They are independent of the
  ELRS RF link — that path stays green even when the RF link is weak.
- A weak-but-clean link shows as WARN with `bad_sync=0`: packets are being
  lost over the air, but whatever arrives is decoded correctly. Persistent low
  RSSI on both antennas (≈ −85 dBm vs a healthy ≈ −30 dBm) points to an antenna
  fault — see `memory/elrs-wiring-diagnosis.md`.
- If `--quiet` is scripted into automation, key on the exit code, not the text.
