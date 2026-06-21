# nova CLI

`nova` is the operator CLI for the NovaROS stack — one front door for everyday
lifecycle, deep diagnostics, hardware management, and recovery. It is a
**control plane**: it routes to existing tools (Makefile, scripts, service HTTP
APIs) and changes **no** runtime behaviour.

Design follows researched, battle-tested conventions (clig.dev, kubectl,
npm/flutter doctor): verb-noun dispatch, examples-first help, `--json`/`--quiet`,
stdout=data / stderr=messaging, mapped exit codes, `--dry-run`, and a doctor
that is read-only by default with `--fix` as an explicit opt-in.

## Install

```bash
sudo ln -sf "$(pwd)/cli/nova" /usr/local/bin/nova
nova help
```

## Architecture (three layers)

```
  bin: cli/nova            dispatch + help only (no logic)
  lib: cli/lib/registry.sh ★ single source of truth — services & peripherals
       cli/lib/common.sh   shared helpers (logging, json, exit codes)
  cmd: cli/cmd/doctor.sh   per-subsystem checks derived from the registry
  ─────────────────────────────────────────────────────────────────────────
  backends (unchanged):    Makefile · scripts/*.sh · pi_connectivity ·
                           service HTTP APIs (:8080 :5003 :5004 :5000)
```

**Registry = single source of truth.** Every service and peripheral is declared
once in `registry.sh`; `doctor` (and future `status`/`hw`/`fix`) iterate those
declarations, so adding a service/device is one line and it appears everywhere —
no coverage drift.

## Commands

```
  nova status              container + port overview     (make ps)
  nova up [--vision]       start the stack               (make up / up-with-vision)
  nova down                stop the stack                (make down)
  nova restart             restart services              (make restart)
  nova build               build images                  (make build)
  nova logs                tail logs                     (make logs)
  nova doctor [--fix]      deep health check + remedies  ★flagship★

  nova hw [detect]         status of every peripheral (from registry)
  nova hw config           auto-set per-Pi device paths (ESP serial, camera)
  nova hw enable vision|vtx|cellular
  nova fix mavros|esp|tx|modem|link    one-command recoveries

  nova fly telem|mode|arm|disarm|land|rtl|kill    flight control
  nova cal status|gyro|level|baro|accel|compass|motor|reboot-fc  calibration
```

Global flags: `--json` (machine output), `--quiet`, `--dry-run`,
`--yes` (skip confirmation prompts).

## hw

`nova hw detect` walks the peripheral registry and reports each device
(`found`/`missing`) with its config/enable hint; `--json` for automation. It
also prints the raw `/dev/serial/by-id` + `/dev/v4l/by-id` inventory for
reference. `nova hw config` re-runs `scripts/configure_hardware.sh` (auto-detect
ESP serial + front camera, patch the per-Pi paths). `nova hw enable
vision|vtx|cellular` wraps the existing enable-later scripts.

## fix

`nova fix <target>` runs the one-command recovery for a recurring failure mode.
Safe, reversible actions run automatically; physical actions (replug,
power-cycle, reboot) are always *instructed*, never performed. All targets honour
`--dry-run`.

```
  nova fix mavros    reconnect MAVROS↔FC (POST /system/reconnect_mavros)
  nova fix esp       ESP serial recovery + MAC-drift re-config + restart
  nova fix tx        downlink-Tx boot-order recovery (guided power-cycle)
  nova fix modem     cellular bearer/CFUN recovery (needs root)
  nova fix link      reset the ELRS link (restart the RC keeper)
```

## doctor

`nova doctor` checks, with severity PASS / WARN / FAIL and an exact fix for each
problem: containers, service health endpoints, FC/MAVROS, ELRS uplink+downlink,
translator, internet-control (local + Tailscale), every peripheral, and a
field-learned deep-check pass (USB `error -71` wedge, ESP MAC drift, thermal
throttle, disk). Exit 0 if healthy, 1 if any FAIL.

```bash
nova doctor                 # human report with remedies
nova doctor --json | jq .   # machine-readable
nova doctor --fix           # apply only SAFE fixes (restart down container,
                            #   reconnect MAVROS, re-run hw config);
                            #   physical fixes are instructed, never auto-run
```

## fly

`nova fly` commands a **real aircraft** over the drone-control API (`:8080`).

```
  nova fly telem            read-only state / battery / GPS readout
  nova fly mode <name>      set flight mode (stabilize alt_hold loiter auto
                            guided brake rtl land poshold acro smart_rtl autotune)
  nova fly arm              arm for manual flight (POST /control/arm)   [confirm]
  nova fly disarm           graceful disarm, escalates to force if needed
  nova fly land             LAND mode
  nova fly rtl              RTL mode                                    [confirm]
  nova fly kill             EMERGENCY force-disarm (POST /disarm/force) — instant
```

Safety model: `arm`, `rtl`, and `smart_rtl` prompt for confirmation; `--yes`
skips the prompt; on a pipe with no TTY a confirmation **refuses** rather than
proceed. `kill` is an emergency stop — it runs immediately with no prompt.
Everything honours `--dry-run` (prints the exact request, commands nothing).
Uses the canonical client endpoints (`/control/arm`, `/control/disarm`) so
virtual-TX setup and force-disarm escalation happen as designed.

## cal

`nova cal` wraps the calibration suite. **All calibration requires disarmed** —
`nova cal` checks armed state and refuses if armed. The motor test spins a
motor, so it is gated behind a "props removed?" confirmation.

```
  nova cal status           what's available (armed state gates everything)
  nova cal gyro             gyro cal (hold still)
  nova cal level            level horizon / AHRS trim (flat surface)
  nova cal baro             reset barometer ground datum
  nova cal accel [--full]   simple (level) | --full 6-point interactive
  nova cal compass          start cal + live progress bar; reboot FC after
  nova cal motor <n> [--throttle PCT] [--duration S]   spin one motor  [PROPS OFF]
  nova cal motor-stop       emergency stop the motor test
  nova cal reboot-fc        reboot the flight controller
```

## What it never does

No changes to services, compose files, Dockerfiles, or app code. Every command
bottoms out in something that already exists — the CLI only organizes and
diagnoses. (`scripts/system_health.sh` remains as a standalone; `nova doctor`
supersedes it with the registry + remediation layer.)
