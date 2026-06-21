# Peripheral driver template (Tier 3)

A copy-and-fill skeleton for a device that needs its bytes **interpreted** (most
devices don't — use the generic [peripheral_bridge](../../peripheral_bridge)
first). All serial I/O, reconnect, health, and the HTTP surface are done; you
fill in two functions.

## How to make a driver

1. Copy this folder:
   ```bash
   cp -r modules/peripheral_drivers/template modules/peripheral_drivers/mydevice
   ```
2. In `driver.py`, fill in:
   - `parse(line)` → return a dict of fields (or `None` to ignore the line)
   - `build_command(body)` → frame/checksum an outgoing command (default: passthrough)
3. Build + run against the device:
   ```bash
   docker build -t novaros/peripheral-mydevice modules/peripheral_drivers/mydevice
   docker run -d --name periph-mydevice --network host \
     --device /dev/serial/by-id/usb-XXXX-if00:/dev/serial/by-id/usb-XXXX-if00 \
     -e PERIPH_DEVICE=/dev/serial/by-id/usb-XXXX-if00 -e PERIPH_BAUD=9600 \
     -e PERIPH_PORT=5006 -e PERIPH_NAME=mydevice novaros/peripheral-mydevice
   ```
4. Add a catalog row in `cli/lib/registry.sh` pointing at it
   (`driver:mydevice`, the right `tier`/`safety`), so `nova peripheral detect`
   classifies it and the manager can run it.

## HTTP

| Method | Path | What |
|--------|------|------|
| GET | `/healthz` | `{ok, name, device, connected, bytes_in, parsed_count, uptime_s}` |
| GET | `/data` | latest parsed reading (your `parse()` dict) |
| POST | `/command` | body → `build_command()` → device |

## Safety

If the device **actuates** (gimbal/gripper/winch), set `safety: actuated` in the
catalog and do NOT expose `/command` without the payload safety gate — see
[docs/PERIPHERALS.md](../../../docs/PERIPHERALS.md) (PERIPH-5.1).
