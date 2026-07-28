# NovaROS — Boot-Time & Fleet-Provisioning Plan

Planning doc (analysis only — no code changed). Covers two linked questions:
1. Why the drone takes ~30 s to link vs the ground's ~10 s, and how to close it.
2. Whether the current setup truly "installs on any new Pi" for a production
   fleet, and what has to change before drones roll off in volume.

The honest headline: **the boot-time fix is easy and safe. The bigger risk for
"several drones rolling off" is that a fresh Pi does NOT come up clean today —
there are two gaps that make drone #2 restart-loop. Fix those first.**

---

## PART 1 — Boot time (~30 s to link)

### Measured breakdown (this Pi)
```
+0.0s   power on
+3.3s   kernel up
+19.6s  userspace boot done  (dockerd active at +19s)
+~21s   containers auto-start → serial opens (~2ms) → RC keeper fires → FIRST CRSF OUT
+~30s   RX finishes bind acquisition → LOCKED
```
`systemd-analyze`: 3.3 s kernel + 16.3 s userspace. Slowest units:
`NetworkManager-wait-online 6.0s`, `docker.service 5.5s`, `postgresql@17 3.8s`,
`containerd 3.4s`, `apt-daily-upgrade 3.1s`, `fstrim 2.8s`.

### Where the ~30 s goes vs ground's ~10 s
| Stage | Ground (native) | Drone (Docker) |
|---|---|---|
| power-on → feeder process exists | ~9 s | ~20 s (waits for dockerd, ready +19 s) |
| → first CRSF out | ~10 s | ~21 s |
| → RX locked | ~0 (TX radiates instantly) | +7–12 s (RX must acquire carrier) |
| **total to link** | **~10 s** | **~30 s** |

Breakdown of our excess: **~10 s Docker layer + ~6 s boot bloat + ~10 s RX bind
(structural, RX-not-TX).** The ESP firmware has ZERO startup delay; the daemon
opens serial in ~2 ms; the RC keeper has no warmup. Nothing in our code sleeps.

### Fix options, ranked by leverage-per-effort
1. **Move the ELRS bridge Docker → native systemd (recovers ~10 s).** Biggest,
   cleanest lever. Feasibility confirmed (see Part 3): both processes are plain
   Python (daemon = 4 pip wheels, producers = stdlib only), RF datapath is
   byte-identical, compose stays on disk as a seconds-fast rollback.
2. **Trim boot bloat (~6 s).** Drop `NetworkManager-wait-online` gate for the RF
   path (the RF link needs no network), and question `postgresql@17` /
   `apt-daily-upgrade` / `fstrim` running on a flight unit. Several seconds back.
3. **Overlap RX bind acquisition (~10 s, parallelized not removed).** Power the
   ELRS RX independently off the 5 V rail so it acquires the ground carrier
   *during* Pi boot instead of after the feeder starts. Turns a serial ~10 s into
   a parallel one. Structural (RX must acquire; TX never does — not a setting).
4. **Fix the USB hub / enumeration.** On a clean direct port the ESP enumerates
   at +0 s; on the failing hub it costs 2–8 s and sometimes `error -71` (total
   dropout). This is the same recurring hardware blocker — it's a reliability fix
   first, a speed fix second.

Best case with #1+#2+#3: drone approaches ground's ~10 s, dominated by boot.

---

## PART 2 — Fleet-provisioning readiness

### What's already good (keep it)
The scaffolding is genuinely fleet-oriented and worth preserving:
- **One-line bootstrap** (`bootstrap.sh`): resolves the real user/home, `git
  clone`s, scrubs the GH token from `.git/config`, hands to `provision.sh`.
- **9-phase provisioner** (`scripts/provision.sh`): host prep → udev → per-Pi HW →
  VTX → vision → cellular → verify → build → up. Flag-gated, mostly idempotent.
- **Auto hardware detection** (`scripts/configure_hardware.sh`): finds the ESP by
  VID and the camera by-id at provision time. FC is glob-resolved at runtime in
  `ros2/entrypoint.sh` (no per-unit edit needed).
- **`nova` CLI** (`cli/`): registry-driven `doctor`/`hw`/`fix`, incl. field-learned
  checks (USB `error -71` wedge, **ESP MAC drift**, thermal, disk). Strong ops tool.

### 🔴 P0 — CRITICAL: a fresh Pi does NOT boot clean today
These will make units restart-loop out of the box. Must fix before any fleet run.
1. **SROS2 keystore is required but never generated.** `ros2/docker-compose.yml`
   sets `ROS_SECURITY_STRATEGY=Enforce` and mounts `/etc/drone/sros2` read-only.
   Nothing in bootstrap/install/provision creates it. `scripts/mk_sros2_keystore.sh`
   is manual and chicken-and-egg (needs the live ROS graph up to introspect). On
   drone #2 with Enforce + empty keystore → mavros/telemetry fail → entrypoint
   tears down → **drone-control restart-loops.**
2. **Web API token required but never generated.** `ros2/docker-compose.yml` mounts
   `/etc/drone/web` and sets `WEB_AUTH_TOKEN_FILE=/etc/drone/web/api.token`;
   `web/app.py` reads it. Provisioning never creates it. Web-control won't come up
   healthy. (HARDENING_LOG says "Phase-2 provisioning generates it per device" —
   that provisioning step does not exist in the flow yet.)

→ Provisioning must generate per-unit `/etc/drone/sros2/keystore` and
`/etc/drone/web/api.token` (and the optional `dash`/`tls`/`nsc`/`atrest`
material as features are enabled) as an explicit phase, OR the fleet image ships
with security in a boot-clean posture and hardens post-enrollment.

### 🟠 P1 — Per-unit personalization (works, but not fleet-clean)
- **ESP MAC baked into tracked source.** `modules/elrs_telemetry/docker-compose.yml`
  and `service.py` carry drone #1's `8C:FD:49:11:26:40`. `configure_hardware.sh`
  rewrites it in-tree per Pi → **every drone has a dirty git working tree**, which
  breaks `git reset --hard` updates and clean re-provision. Should read from a
  per-unit config file, not mutate committed source.
- **Shared Mongo credentials committed** (`docker-compose.yml`:
  `novaros`/`novaros_secure_pwd`) — identical on every unit.
- **Hardcoded Tailscale IP `100.81.21.121`** (drone #1) in `system_health.sh`,
  docs, and baked into cert SANs (`mk_dashboard_pki.sh`). Tailscale is also **never
  installed or enrolled** by any script — manual per drone.
- **BLE advertise name `novadrone-pi`** identical per unit → collides if two drones
  are in BLE range.
- **`/home/novaedge1` absolute paths** and `novaedge1` username assumptions
  (`rf_phase_launcher.py`, `drone_bridge/__init__.py`, `DEPLOY.md`).
- **Hostname uniqueness not scripted** (manual Pi Imager step).
- **Cellular is Jio-only** (single `pi_connectivity/carriers/jio.env`, dev-bench
  route metric) — fine if the fleet is all-Jio, else needs per-unit carrier.

### 🟡 P2 — Secrets & supply chain
- **GH token typed on the curl line per drone** (no deploy key / read-only PAT /
  golden image). Manual secret handling that doesn't scale and is easy to leak.
- **Bootstrap clones the OLD repo name** (`Nova-robotics-drone-control-1`) while the
  working origin is now `novaros`. GitHub redirects, but update `bootstrap.sh`
  (owner/name) and `docs/ONE_LINE_INSTALL.md` to `novaros` for clarity.
- Revoke the exposed PAT (separate, owner action).

---

## PART 3 — Native ELRS: feasibility & recipe (the Part-1 #1 fix)

**Verdict: feasible, low-risk, ~half a day incl. testing.** RF behavior is
unchanged (same Python, pyserial, mux write path, 200 Hz bucket, 50 Hz keeper).

**Deps:** daemon needs `pyserial==3.5 flask==3.0.3 flask-sock==0.7.0
simple-websocket==1.0.0`; producers need nothing (stdlib). Host venv
`/opt/novaros-env` exists but lacks `flask-sock`/`simple-websocket` — add them (or
a dedicated `/opt/elrs-venv`).

**The three container-isms to translate (the only real work):**
1. **`/app/` hardcoding** in `run_producers.py` (children at `/app/*.py`). Native
   fix: point the supervisor at the real `tools/` dir (a source edit to those 5
   constants is cleanest; a `/app → tools` symlink works without editing).
2. **Serial permission** (Docker used `privileged + /dev:/dev`). Native: run the
   unit as a `dialout` user, or add a udev rule granting the service user the ESP
   tty. The existing `99-esp32-no-modemmanager.rules` (MM-ignore) is still needed
   and unrelated to this.
3. **Pidfile `/tmp` semantics** — `producer_safety.py` honors
   `PRODUCER_PIDFILE_DIR` but `run_producers.py` hardcodes the purge glob to
   `/tmp`. Keep the dir `/tmp` so the boot-purge still matches (host-PID-collision
   risk is small and covered by the live-PID check).

**Config → EnvironmentFiles** (mirror the compose `environment:` blocks):
`/etc/nova/elrs.env` (`ELRS_SERIAL_DEVICE`, `ELRS_PORT=5003`, `ELRS_TX_RATE_HZ=200`)
and `/etc/nova/producers.env` (`DRONE_CONTROL_URL`, `ELRS_PRODUCER_HZ=50`,
`PRODUCER_PIDFILE_DIR=/tmp`). Note: `ELRS_SERIAL_DEVICE` is the per-unit ESP path —
this is the natural place to kill the in-tree MAC rewrite (P1) by sourcing it here.

**Two systemd units** (mirror the repo's one real recipe,
`scripts/install_peripheral_manager.sh` — heredoc unit referencing repo code in
place, installed by a numbered `provision.sh` phase, torn down in `uninstall.sh`).
Unlike that oneshot example, these are long-lived: add
`[Install] WantedBy=multi-user.target`, `Restart=always`, `systemctl enable --now`.
`elrs-producers.service` gets `After=/Wants=elrs-telemetry.service`.

**Cutover (must be strict to protect the downlink):** `docker compose down` the
elrs stack FIRST, then `systemctl enable --now` the two units. Never run both — a
double serial-open corrupts the mux stream. Verify: `curl :5003/healthz`
(serial=true) + `:5003/stats` (rc_count & bytes_out climbing = downlink alive).

**Rollback:** compose files + prebuilt images stay on disk untouched →
`systemctl stop` the units, `docker compose up -d` restores the old path in seconds.

**CLI integration:** `cli/lib/registry.sh` restart hints are `docker restart
elrs-*`. When native, add a `systemctl restart` variant for the `elrs`/`producers`
rows so `nova doctor --fix` still heals them.

---

## PART 4 — Recommended fleet model

The current model is **per-Pi provisioning** (clone + build on each unit, ~25–40
min, mutates tracked source). For volume, move toward:

**A. Golden-image + first-boot personalization (recommended for scale).**
Build one unit fully, snapshot the SD as a golden image, flash clones, and on
first boot a `nova-firstboot.oneshot` service personalizes the unit:
- generate per-unit identity: hostname, BLE name, Mongo password, SROS2 keystore,
  web api.token, dashboard/TLS material;
- write `/etc/nova/unit.env` from detected hardware (ESP MAC, camera by-id) instead
  of rewriting tracked source;
- enrol Tailscale (`tailscale up` with an auth key), set metrics/carrier.
This removes the per-unit build time, the git-dirty problem, and the manual token
step — the image is identical, only `/etc/nova/*` differs per drone.
Caveat: golden image ships `.git` + source (relevant to the code-protection track —
see `docs/CODE_PROTECTION.md`); a release image should drop `.git`.

**B. Keep per-Pi provisioning but close the gaps.** If you stay with the one-liner,
add provisioner phases for: keystore gen, token gen, per-unit `/etc/nova/unit.env`
(stop mutating source), Tailscale enrol, unique hostname/BLE name, Mongo password.

Either way, the **per-unit config file `/etc/nova/unit.env`** is the key
abstraction to introduce — it's what lets one identical codebase run on drone #1
and drone #50 without editing tracked files.

---

## PART 5 — Ordered action list

**Before ANY fleet rollout (P0):**
1. Provisioner generates `/etc/drone/sros2/keystore` per unit (or ship boot-clean
   security posture). Fixes the drone-control restart-loop.
2. Provisioner generates `/etc/drone/web/api.token` per unit.
3. Prove a truly fresh Pi reaches all-green `nova doctor` with no manual steps.

**Boot-time win (do alongside, independent):**
4. Native ELRS systemd units + `/etc/nova/elrs.env` (Part 3). Recovers ~10 s.
5. Drop the `network-online` gate for RF; prune unneeeded boot units (~6 s).
6. Independent RX power to overlap bind (~10 s parallelized). Fix the USB hub.

**Fleet-clean (P1):**
7. Introduce `/etc/nova/unit.env`; source ESP MAC/camera/BLE-name/hostname from it;
   stop rewriting tracked source in `configure_hardware.sh`.
8. Per-unit Mongo password; Tailscale install + `tailscale up` enrolment; unique
   hostname + BLE name.
9. De-hardcode `/home/novaedge1` paths and the `100.81.21.121` Tailscale IP.

**Supply chain (P2):**
10. Deploy key / read-only token (or golden image) instead of pasting a PAT per
    drone. Update `bootstrap.sh` + docs to the `novaros` repo name. Revoke old PAT.

**Decision to make:** golden-image (A) vs per-Pi provisioning (B). Recommend A for
volume — it's the only one that removes per-unit build time AND the git-dirty
problem in one move.

---

## PART 6 — Implemented (branch `fleet-provisioning-boot`, 2026-07-28/29)

Built + validated on drone #1 (live). New scripts under `scripts/`:
| Script | Purpose |
|---|---|
| `gen_unit_env.sh` | writes `/etc/nova/unit.env` (per-unit ESP path, hostname, unique BLE name, unit id); idempotent, operator-override-safe |
| `gen_web_token.sh` | per-device `/etc/drone/web/api.token` (never rotates an existing token) |
| `ensure_sros2_keystore.sh` | validates/delivers the SROS2 keystore; **fails loud instead of silent restart-loop**; Enforce untouched |
| `fleet_preflight.sh` | one go/no-go gate for all fresh-boot preconditions |
| `gen_elrs_env.sh` | native ELRS EnvironmentFiles + gitignored compose `.env`, ESP path from `unit.env` |
| `install_elrs_native.sh` | `setup`/`install`/`cutover`/`rollback`/`uninstall` for native systemd ELRS |

**Native ELRS (the ~10 s boot win):** ELRS now runs as `elrs-telemetry.service` +
`elrs-producers.service` (venv `/opt/elrs-venv`). Measured native start→serial =
**0.58 s** (vs container's dockerd at +19 s). RF datapath byte-identical; survived
SIGKILL of both services; 900 uplink stayed locked. `make up` auto-skips the elrs
container while the native service is active (no double serial-open).
**Rollback:** `sudo ./scripts/install_elrs_native.sh rollback`.

**Fleet-clean landed:** per-unit `/etc/nova/unit.env`; ESP MAC no longer rewritten
into tracked source (compose reads `${ELRS_SERIAL_DEVICE}` from a gitignored `.env`;
`configure_hardware.sh` writes host state, leaving git clean); `nova doctor`/`fix`
native-aware; `bootstrap.sh`/install docs → `novaros`; Tailscale IP auto-detected.

**Deferred (need coordination — touch running auth / pairing / certs):**
per-unit Mongo password rotation, BLE advertise-name rename (breaks the paired
tablet), scripted unique hostname, dashboard cert SAN de-hardcode. Do these on a
staging unit, not the live drone.

**Known-unrelated FAILs at time of build:** drone-control/FC (FC off USB, `error
-71` hardware), mongo container down — both pre-existing, not from this branch.
