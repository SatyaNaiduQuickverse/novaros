# gps_nmea — USB GPS driver (Tier 3 reference)

The worked example of a Tier-3 driver (built from `../template`). Parses a USB
GPS's NMEA stream into structured telemetry — what the generic passthrough would
only give you as raw bytes.

- **Catalog:** `cli/lib/peripherals.json` maps GPS by-id names → `driver:gps_nmea`,
  Tier 3, baud 9600.
- **Image:** built by `make build` as `novaros/peripheral-gps_nmea`.
- **Auto-launch:** plug a recognised USB GPS → the peripheral manager starts this
  driver (hot-plug), or `sudo nova peripheral reconcile`.

## HTTP (default port from the manager)

| Method | Path | Returns |
|--------|------|---------|
| GET | `/healthz` | `{ok, name, device, connected, bytes_in, sentences, uptime_s}` |
| GET | `/data` | `{lat, lon, alt_m, sats, fix, speed_kn, course, time_utc}` |

`fix`: 0 = no fix, 1 = GPS, 2 = DGPS. `lat`/`lon` are signed decimal degrees.

## Manual run

```bash
docker run -d --name periph-gps --network host \
  --device /dev/serial/by-id/usb-XXXX-if00:/dev/serial/by-id/usb-XXXX-if00 \
  -e PERIPH_DEVICE=/dev/serial/by-id/usb-XXXX-if00 -e PERIPH_BAUD=9600 \
  -e PERIPH_PORT=5006 novaros/peripheral-gps_nmea
curl localhost:5006/data
```

## Make your own driver

Copy `../template`, fill in `parse()` — this file is the reference for how.
