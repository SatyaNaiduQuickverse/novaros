# Connecting peripherals to NovaROS

How NovaROS supports plugging in (almost) any drone peripheral — gimbals,
cameras, RC receivers, sensors, payloads, comms — and the rule that we should
never have to tell a client *"we'll have to build that."*

This is a **design + architecture** doc. It changes nothing in the running
stack on its own; everything described here is **additive** (new optional plugs,
new list entries, new driver containers that only run when a device is present).
The existing FC / ELRS / cameras / web / Android paths are untouched.

---

## The core principle: generic-first, so "it connects" is always true

We don't know what device a client will want next, and we can't pre-build a
driver for every protocol on earth. So the architecture is **generic-first**:
the default paths are generic, an unknown device still connects and streams, and
a hand-written driver is the rare exception — never the rule.

There are exactly **two places** to plug something in:

- **Into the Cube (flight controller)** — flight/control gear. ArduPilot already
  speaks the protocol; data flows **Cube → Pi → app** automatically.
- **Into the Pi (USB/serial/CAN/GPIO)** — computer-y gear (cameras, sensors,
  custom payloads). The Pi sees it.

Rule of thumb: *flight/control → Cube; data/compute → Pi.*

---

## Three tiers of support

| Tier | Covers | Answer to a client | Build? |
|------|--------|--------------------|--------|
| **1 — out of the box** | Anything ArduPilot already speaks (long list), any MAVLink device, standard USB camera, standard RC | "Yes, plug it in." | none |
| **2 — generic passthrough (config)** | *Any* serial/USB device — the generic bridge exposes its raw stream even for a protocol we've never seen | "Yes — plug it in, tell us the port." | none, config only |
| **3 — small driver** | Only exotic gear whose bytes must be *interpreted* (e.g. a specific thermal cam's framing) | "Yes, supported — quick add." | bounded, from a template; never a rebuild |

The piece that kills *"we have to build it"* is the **generic serial/USB
passthrough driver** (Tier 2): plug in anything serial → its data flows
immediately, no protocol knowledge required. Interpreting the bytes into pretty
telemetry is the *only* thing that is ever optional extra work — and even that is
template-filling, or an ArduPilot **Lua** script with zero Pi code.

---

## Tier 1 — what already works through the Cube (no build)

ArduPilot auto-detects and exposes a huge range; we just read it over MAVROS:

- **RC in:** CRSF/ELRS, SBUS, PPM, PWM, DSMX/DSM2, iBUS, GHST, SUMD, FPort —
  auto-detected on a UART. (We already use the CRSF/ELRS path.)
- **Gimbals:** MAVLink Gimbal Protocol v2, SToRM32, SimpleBGC, PWM gimbals —
  standards-compliant ones are auto-discovered.
- **Cameras:** MAVLink camera components self-advertise (heartbeat + a
  capability/definition file).
- **Payloads/actuators:** every output is a reassignable `SERVOn_FUNCTION`
  (gripper, winch, parachute, camera trigger, lights…), commanded with `DO_*`.
- **Smart bus:** DroneCAN/UAVCAN devices auto-enumerate.
- **FC-side custom drivers:** ArduPilot **Lua** scripts can drive new hardware
  on the FC with no recompile and no Pi code.

For all of these, the integration is **set one parameter and read it over
MAVROS** — there is nothing to build on the Pi.

---

## Tier 2 — generic passthrough on the Pi (config only)

For anything wired to the Pi that we don't have a named driver for, the
**generic serial/USB passthrough driver** handles it:

- Matches the device (by USB id / VID:PID), opens it at a configured baud.
- Exposes the **raw byte stream** (read) and a **write path** over an endpoint
  / topic.
- The device connects and streams **without us knowing its protocol.**

So a brand-new sensor or radio is "plug it in + add one manifest line with the
port/baud" — Tier 2, no code.

---

## Tier 3 — a small driver (rare, bounded)

Only when raw bytes must be *interpreted* into structured telemetry/commands
(some vendor gimbals, thermal cameras, proprietary framing). Then:

- Copy the **driver-container template** (`PERIPH-1.5`), fill in the parse/encode.
- It plugs into the same registry + manager + doctor as everything else.

This is hours/days of bounded work from a known template — **never** a redesign.
And it's the same place every platform (QGC/Mission Planner/Auterion) ends up:
the long tail needs a driver; the trick is making that the exception.

---

## How it's wired together (the framework)

1. **Manifest (config-as-data)** — one row per device type in the nova registry:
   `key · attach-point (fc|pi) · bus (usb-serial|uart|can|i2c|gpio|usb-video) ·
   match (by-id/VID:PID) · protocol · driver (none|generic|<name>) ·
   capabilities · safety-class (passive|actuated)`.
   Adding a device = adding a row. (Same single-source-of-truth pattern as the
   existing `nova` registry.)
2. **udev hot-plug** — on plug/unplug, match the device to its manifest row.
3. **Thin peripheral manager** — starts the matching driver container on plug,
   stops it on removal. Reuses the existing compose/sidecar pattern. Detect +
   launch only; no business logic.
4. **`nova peripheral list|detect|status`** — see what's plugged in, what
   matched, driver health. Surfaces in `nova doctor`.
5. **Generic passthrough driver** — the Tier-2 catch-all.
6. **Driver template** — the Tier-3 starting point.

FC-connected gear skips 2–6 entirely: it's read over MAVROS (route FC→Pi).

---

## Safety (non-negotiable for anything that moves)

Actuated payloads — grippers, winches, sprayers, anything that physically acts —
go behind the same confirmation/arming gate as `nova fly arm`: explicit confirm,
sensible arm-state checks, and a defined link-loss behavior. Passive devices
(sensors, cameras) have no such gate.

---

## Risks / gotchas (called out so they're not surprises)

- **SBUS on the Pi needs a hardware inverter** (74HC04); the Pi UART can't
  invert. CRSF needs none — prefer it, or wire SBUS to the Cube.
- **Voltage:** mind 3.3 V vs 5 V; USB-serial adapters (FTDI) need low-latency
  mode for clean timing.
- **RC over MAVLink is laggy + sysid-gated** — keep latency-critical RC on the
  FC's native path, not companion override.
- **Pi limits:** high-rate decode and heavy drivers cost CPU/heat; heavy drivers
  are opt-in (like vision) so they can't throttle the realtime path.

---

## Build order

See tasks `PERIPH-0.x … 5.x`. Phase 0 = this design + schema + device inventory
(no code). Phase 1 = the thin framework incl. the generic passthrough. Phase 2 =
the Tier-1 Cube paths (gimbal/camera/payload/RC). Phase 3 = adapters (SBUS).
Phase 4 = prove with one real device, then add vendor drivers on demand. Phase 5
= safety, doctor/guardrails, operator docs.

**Discipline:** build the framework thin and prove it end-to-end with **one real
device** before scaling — no speculative "supports everything" code.
