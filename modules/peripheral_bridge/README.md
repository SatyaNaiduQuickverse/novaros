# peripheral_bridge — generic serial/USB passthrough

The Tier-2 catch-all from [docs/PERIPHERALS.md](../../docs/PERIPHERALS.md): point
it at **any** serial/USB device and it streams the raw bytes out and lets you
write bytes in — **with no knowledge of the device's protocol.** That's what lets
NovaROS say "yes, it connects" for a device nobody has specified yet.

It does NOT interpret the protocol. Turning the raw stream into nice telemetry is
optional later work — either a dedicated driver from the template (Tier 3) or an
ArduPilot Lua script on the FC.

## Run it (manual, for any serial gadget)

```bash
PERIPH_DEVICE=/dev/serial/by-id/usb-XXXX-if00 PERIPH_BAUD=9600 PERIPH_NAME=mysensor \
  docker compose -f modules/peripheral_bridge/docker-compose.yml --profile manual up -d
```

(The peripheral manager, PERIPH-1.3, will template this automatically per matched
unknown device. Until then, run it manually as above.)

## HTTP API (default port 5005)

| Method | Path | What |
|--------|------|------|
| GET | `/healthz` | `{ok, name, device, connected, baud, bytes_in, bytes_out, uptime_s}` |
| GET | `/raw?n=256` | last N bytes as hex |
| GET | `/lines?n=20` | last N newline-delimited text lines (utf-8 best-effort) |
| GET | `/stream` | chunked live hex stream |
| POST | `/write` | body = bytes to send; `?hex=1` to send hex-encoded input |

Examples:

```bash
curl localhost:5005/healthz
curl 'localhost:5005/lines?n=5'           # e.g. NMEA sentences from a USB GPS
curl 'localhost:5005/raw?n=64'
printf '\$PMTK220,1000*1F\r\n' | curl --data-binary @- localhost:5005/write
```

## Notes / limits

- Read-only except `/write`. For anything that **actuates**, gate it behind the
  payload safety model (PERIPH-5.1) — do not expose raw `/write` to actuators
  without a confirm/arming gate.
- Baud must match the device (default 115200; GPS is often 9600).
- One container per device. `network_mode: host` so the port is on localhost.
- Auto-reconnects if the device drops; `/healthz` returns 503 while disconnected.
