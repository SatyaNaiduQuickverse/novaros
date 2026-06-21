# How to add a peripheral

Plain-English steps for connecting something new — a gimbal, camera, RC
receiver, sensor, or payload. For the architecture behind this, see
[PERIPHERALS.md](PERIPHERALS.md). **Rule of thumb: flight/control gear → the
Cube; data/compute gear → the Pi's USB.**

---

## Decide where it plugs in

| You have… | Plug into | Then |
|-----------|-----------|------|
| Gimbal, gripper, servo, relay, parachute, RC receiver, smart-CAN device | **the Cube** | set one FC parameter → command it with `nova payload …` / `nova gimbal …` |
| USB camera | **Pi USB** | already handled (`nova peripheral detect` shows it) |
| USB/serial sensor or radio (GPS, lidar, gas, …) | **Pi USB** | `nova peripheral detect` → it streams via the generic bridge |
| Exotic vendor device needing its bytes decoded | **Pi USB** | copy the driver template (rare) |

---

## Case A — plug into the Cube (gimbal / payload / RC)

1. Wire it to a spare Cube port (UART/AUX/CAN).
2. In Mission Planner (or `nova fly`/params), set the function:
   - Gimbal → mount params; Gripper → `SERVO_x_FUNCTION=28` + `GRIP_ENABLE=1`;
     generic servo → `SERVO_x_FUNCTION=` a scripting/RCpassthrough number;
     RC receiver → just plug into RCIN (auto-detected).
3. Command it (data routes Cube → Pi automatically):
   ```bash
   nova gimbal aim -30 90        # point gimbal
   nova payload gripper release  # actuate gripper
   nova gimbal trigger           # camera shutter
   nova fly rc                   # see RC channels the FC decoded
   ```
   If the FC isn't configured for it yet, the command is **rejected cleanly**
   (`MAV_RESULT=4`) — configure the param, then it works.

## Case B — plug into the Pi (camera / sensor)

1. Plug into a USB port.
2. Check it's seen:
   ```bash
   nova peripheral detect        # classifies every plugged device
   ```
   - A **camera** shows as `camera-uvc` (handled).
   - A **known serial type** (e.g. GPS) shows its type.
   - **Anything else** shows `unknown→generic` — that's fine, it still streams.
3. Bring it up. Easiest — one command (set the device's baud; GPS is usually 9600):
   ```bash
   sudo nova peripheral bridge /dev/serial/by-id/usb-XXXX-if00 --baud 9600
   curl localhost:5005/lines        # see its data
   ```

**Plug-and-play (recommended):** hot-plug is installed by provisioning
(`--no-hotplug` to opt out), so a plugged device auto-bridges. If a device needs
a non-default baud, register it once so auto-bridging uses it:
```bash
sudo nova peripheral add u-blox --baud 9600 --name gps   # match = part of the by-id name
nova peripheral status                                   # what's streaming
```
(Default baud is 115200; only `add` devices that differ.)

## Case C — exotic device needing decoding (rare)

Only if the raw stream must be parsed into structured fields. Copy the template:
```bash
cp -r modules/peripheral_drivers/template modules/peripheral_drivers/mydevice
# fill in parse() / build_command(), then add a catalog row in cli/lib/registry.sh
```
See [modules/peripheral_drivers/template/README.md](../modules/peripheral_drivers/template/README.md).

---

## Wiring quick-reference (the gotchas that bite)

| Signal | On the Pi | Note |
|--------|-----------|------|
| **CRSF / ELRS** | UART or USB-serial | **no inverter** — prefer this for RC on the Pi |
| **SBUS** | UART **+ hardware inverter** (74HC04 or transistor) | the Pi UART can't invert; or wire SBUS to the **Cube** instead |
| **USB-serial (FTDI)** | USB | enable low-latency mode for clean timing |
| **3.3 V vs 5 V** | — | match levels; the Pi GPIO/UART is **3.3 V** (5 V can damage it) |
| **Baud** | — | set per device (`PERIPH_BAUD`); GPS is usually 9600 |

---

## Safety — anything that MOVES

Grippers, winches, sprayers, servos, gimbals = **actuated**. Rules:

- Every `nova payload …` / `nova gimbal aim/roi` command is behind a
  **confirmation gate** — it asks before acting (`--yes` to skip; it **refuses**
  on a blind pipe with no terminal).
- Mark actuated devices `safety: actuated` in the catalog so tools treat them
  carefully (the generic passthrough never exposes a raw write to an actuator).
- Link-loss is handled by the **FC's failsafe** (configure RTL/Land/Hold) — the
  payload does not act on its own when the link drops.
- Do a **ground test, props/payload clear** before flying a new actuator.

---

## Confirm it worked

```bash
nova peripheral detect     # is it seen + classified?
nova peripheral status     # is its bridge streaming?
nova doctor                # overall health incl. peripheral bridges
```
