# NovaROS — Full Architecture Reference

Police/public-safety drone platform. Raspberry Pi 5 (8GB, Debian Trixie) + CubeOrange/Pixhawk
FC (ArduCopter, USB serial 115200) + ELRS RF + Hailo-8 vision. ROS 2 Humble + MAVROS +
FastAPI, deployed via Docker (+ native systemd for the RF path). This is the exhaustive map;
per-subsystem memory files hold the running history.

---

## 0. The one architectural truth
**There is exactly ONE commanding surface to the flight controller:**
`drone-control 127.0.0.1:8080` (FastAPI) → `virtual_tx` (software RC override, `OverrideRCIn`
on `/mavros/rc/override`, 50 Hz, deadzone→expo→EMA→rate-limit) → MAVROS → FC serial.
Everything that flies the drone converges here. Mode-aware failsafe: hover (0.44 mid-stick)
in ALT_HOLD/LOITER, idle in STABILIZE. All MAVROS service calls serialized through one
`_svc_lock`; futures resolved by the single `rclpy.spin()` thread owned by `telemetry`.
Stale-client rebuild on FC-reboot edge-detect keeps it alive across FC restarts.

## 1. The three control transports (all funnel into :8080)
```
(1) RF/ELRS   ground TX ─900MHz─► drone RX ─► ESP32-C6 ─USB─► elrs:5003 ─/ws/channels─►
                                               drone-bridge TRANSLATOR (50Hz, CH5-gated) ─┐
(2) BLE/phone phone ─BLE(GATT)─► drone-bridge ─NSC Noise_KK+PQ─► RPC ─httpx─────────────┤─► :8080 → virtual_tx → MAVROS → FC
(3) Web/net   browser ─► web-control:5000 ─/api/*(bearer)──────────────────────────────┘
```
- **RF is software-routed**, not wired to the FC: CRSF decoded on the Pi, replayed as HTTP by
  the translator. Link-loss ≥300 ms → translator goes **silent** (ArduPilot's own failsafe fires).
- **Arbitration**: translator's **CH5 gate** — RF drives virtual_tx only when CH5=ARM; else it
  yields to the phone/web HTTP path. Only one owner of virtual_tx at a time.

## 2. Container / service topology
| Service | Port | Deploy | Restart | Role |
|---|---|---|---|---|
| drone-control | 8080 (loopback) | Docker (ros2/) | unless-stopped | MAVROS+FastAPI (entrypoint supervises both as one unit) |
| **elrs-telemetry** | 5003 | **native systemd** | Restart=always | ELRS RX reader (moved off Docker; 0.58s start) |
| elrs-producers | — | native systemd | **disabled** | downlink feed — REMOVED (uplink-only) |
| drone-bridge | 5004 (loopback) | Docker | unless-stopped | BLE GATT + NSC + CRSF→HTTP translator + telemetry pump |
| web-control | 5000 (host) | Docker | unless-stopped | Flask UI, proxies /api→:8080 /vision→:8081 |
| mtls-terminator | 8443 | Docker (gated) | — | control-plane mTLS → :8080 (Nova Fibre CA) |
| dash-terminator | 8444 | Docker (gated) | — | dashboard mTLS → :5000 (separate dash CA) |
| novaros-mongodb | 27017 | Docker | unless-stopped | present, **no consumer** |
| vision-detect | 8081 | Docker (opt-in `restart:no`) | — | Hailo YOLOv8s + tracker |
| pi-cam | 8090 | Docker | — | retired hardware, excluded from `make up` |
| peripheral-bridge | 5005 | Docker (`manual` profile) | — | generic serial passthrough (per-device) |
Boot: dockerd restart-policy brings back containers (~+19s); native ELRS via multi-user.target
(~+0.6s). `make up` **skips the elrs container when the native service is active** (no double open).

## 3. Flight-control core (ros2/src/drone_control/drone_control/)
- **Threading**: one rclpy node+spin (owned by `telemetry`); virtual_tx has its own 50 Hz publish
  thread; FastAPI (uvicorn 127.0.0.1:8080) sync handlers busy-wait on futures under `_svc_lock`.
- **Endpoints (80+)**: control (`/control/arm|command|...`, /command 50Hz rate-limit-exempt),
  raw (`/arm`, `/disarm/force` param2=21196 force-magic), `/mode` (12 modes), telemetry, params
  (deny FENCE_/FS_/ARMING_/BRD_SAFETY* → 403), calibration, camera, feeds, vision-lock,
  precision-land, payload/gimbal, safety, fence, `/system/reconnect_mavros`.
- **Telemetry out**: subscription callbacks write a shared dict; `/telemetry` returns a snapshot
  (~10 Hz + delivery lag). Orientation primary from `/mavros/local_position/pose`, falls to raw
  IMU when local_position stale >0.5s (no-GPS/GPS-loss). compass-cal takes a raw MAVLink side-channel.
- **Resilience**: `_maybe_rebuild_clients` (cooldown+lock), reconnect edge-detect on connected
  False→True, `_recreate_clients_after_reboot` (~12s after reboot_fc), manual reconnect endpoint.

## 4. RF / ELRS — UPLINK-ONLY (downlink removed 2026-07-29)
- **Hardware**: single ESP32-C6 (v2 firmware, `drone_bridge.ino`), two UARTs muxed onto one
  USB-CDC (5-byte `0xCAFE` frame): CHAN_RX(2)=uplink RP4-class Rx, CHAN_TX(1)=downlink Ranger 2G4.
  GPIO7/5=UART0(Rx), GPIO16/17=UART1(Tx), UART_BAUD=420000.
- **Daemon** `service.py` (:5003): reader→`mux.CHAN_RX`→CRSF parse→`/channels`,`/link`,`/ws/channels`;
  token-bucket TX. **Downlink surgically removed**: writer thread not started, 5 `/telemetry/*`
  POST routes 404, `bytes_out=0`, elrs-producers disabled, compose service gated `profiles:[downlink]`.
  Uplink RX path byte-identical/untouched. Reversible (markers `[DOWNLINK REMOVED 2026-07-29]`).
- **Current RF issue (unresolved)**: 900 MHz uplink stress test → ~92% clean but recurring
  **FHSS sync-loss** (~1 fade/2min, brief LQ=0 blackouts, instant recovery). Ruled out 2.4GHz
  emitter/ESP/mux/Pi-power/SIM7600. Fix = matched-latest ELRS fw + uplink telemetry OFF + TCXO RX.
  See `~/nova_rf_captures/UPLINK_STRESS_REPORT.md`.

## 5. Vision / camera / video
- **Camera** `camera.py`: kernel-direct `v4l2-ctl --stream-mmap` (23.5 vs 16.4 fps over ffmpeg),
  SOI/EOI JPEG split, rolling-window fps; drone-control is sole v4l2 owner. tracking(front)+ground cams.
- **vision-detect** (:8081) `detector.py`: YOLOv8s on Hailo-8 (PCIe), HTTP-pulls snapshots (never
  fights /dev/video0), KCF+Kalman+HSV tracker with 3-gate drift + template-NCC occlusion (2 bad
  frames → rewind KCF from last-good), on-demand HUD JPEG encode. `/frame`,`/state`,`/lock`.
- **vision-lock** (drone_bridge/vision_lock.py): Option-D 16-code CH8 + CH9-12 box, selection FSM
  (debounce 3), 6-rule engage gate (READY, ≥100ms stable, link-age≤500ms, freshness≤500ms, IoU idemp).
- **Video channels**: two independent `BroadcastRouter`s over one 4-source registry
  (front/vision/ground/black) — `vtx_broadcast.router`→analog 5.8GHz via J7 composite (vtx_renderer.py,
  pygame/Wayland/KMS, NOT /dev/fb0), and `inet_router`→internet/Android. `/vtx/*`,`/inet/*`,`/feeds`.

## 6. Phone / web / BLE
- **web-control** (:5000): Flask, proxies /api/*→:8080 (+server-timestamp on control/command),
  /vision/*→:8081; dual-mode bearer (constant-time, page shell open); dashboard keymaps/tuner/mission.
- **drone-bridge** (:5004 loopback debug): BLE GATT on BlueZ DBus (Nordic-UART UUIDs, adv name
  from unit.env), RPC (10-byte framed, reassembly + DoS caps), adapters (phone-schema→:8080),
  telemetry pumps (drone :8080 @10Hz, elrs :5003 @5Hz → 32-byte digest), ServiceRegistry `/healthz`.

## 7. Calibration / precision-land / peripherals
- **Calibration**: disarmed-gated MAV_CMD flow — motor test (DO_MOTOR_TEST 209, emergency stop
  force-disarms), gyro/level/baro (PREFLIGHT_CALIBRATION 241), 6-pos accel (ACCELCAL 42429),
  compass (DO_*_MAG_CAL 42424-6, raw MAG_CAL_PROGRESS/REPORT decode off /uas1/mavlink_source
  BEST_EFFORT), reboot_fc (246) + client rebuild.
- **Precision-land**: GPS-free QR, per-axis anti-windup PID (KP.35/KI.08/KD.15, I_LIMIT.3), EMA
  filter (.4), center-gated tapered descent, QR-size≥0.4→FC LAND, search-timeout abort; fail-safe
  at-rest gain load. 15 Hz loop via virtual_tx.
- **Peripherals** ("connect anything"): 3-tier (Cube/MAVROS · generic passthrough · driver template),
  `peripherals.json` catalog, safe-by-construction auto-bridge (only `periph-*`, only passive/generic),
  udev+systemd hot-plug reconcile. Payload/gimbal/camera via DO_SET_SERVO/GRIPPER/RELAY/MOUNT/ROI/DIGICAM,
  client-side confirm gated. (Note: no rangefinder/benewake code in repo — that was FC-param bench work.)

## 8. Connectivity
- **Dual-uplink** (pure kernel routing, no app logic): WiFi wlan0 metric **600** (bench primary),
  cellular wwan0 (SIM7600/Jio, APN jionet) metric **1050** (sole route in flight, IPv4-only).
  `pi_connectivity/` enforces the split.
- **Cellular black-hole recovery**: wwan0-bound curl probe + settle-window (4×10s), ladder
  L0(restart MM)/L1(simple dis/connect ~10s)/L2(`mmcli --reset`+3GPP-reg wait ~30-60s); L3 USB
  power-cycle NOT implemented (HW). NM dispatcher (180s cooldown + flock) self-heals on wwan0 events.
  Operator: `nova fix modem`.
- **Fibre tether**: eth0 static 192.168.50.10/24, autoconnect-priority 100, **no gateway/DNS** (never
  a default route → doesn't disturb internet). Ground-Pi reaches :8443 mTLS over it (cert SAN).
- **Tailscale** (100.81.21.121): used, **never script-installed** (manual per unit).

## 9. Security — trust boundaries (see docs/security/)
| Boundary | Mechanism | Prod status |
|---|---|---|
| BLE | Nova Secure Channel: Noise_KK X25519 mutual-auth (pinned pubkeys) + ChaCha/AES-GCM + **ML-KEM-1024 hybrid PQ**, fail-closed, drone=responder | **ON** |
| Control :8080 | mTLS :8443 (socat, client-cert verify, TLS 1.3 floor, opt CN-pin) | built, **HELD** gated |
| Dashboard :5000 | bearer token (const-time) + mTLS :8444 (separate CA, P-384) | token **ON**, mTLS staged |
| DDS graph | SROS2 **Enforce** + ROS_LOCALHOST_ONLY; governance ENCRYPT/SIGN; CA keys offline | **ON** |
| At-rest tuning | AES-256-GCM + HKDF-SHA384, NOVAENC1, fail-safe type-preserving loader | **DORMANT** (by design) |
| /params→FC | denylist FENCE_/FS_/ARMING_/BRD_SAFETY* → 403 | **ON** |
| HTTP mutations | rate-limit 240/min (50Hz stick exempt) | **ON** |
| FC MAVLink | MAVLink2 signing (B4) | staged (HW) |
`/etc/drone/` tree: nsc/ (BLE keys) · tls/ (control CA) · dash/ (dashboard CA+.p12) · sros2/ +
sros2-ca-offline/ · atrest/ (dormant) · web/api.token · mongo/root.pw.

## 10. Ops / build / provisioning
- **`nova` CLI** (registry-driven single-source-of-truth): doctor[--fix]/hw/peripheral/fix/fly/cal/
  payload/gimbal + Makefile wrappers (up/down/build/restart/ps/logs). `svc_state`/`svc_restart` are
  native-OR-docker aware. confirm() refuses to arm from a blind pipe.
- **Makefile**: 4 compose projects; `_check_disk` ≥6GB; `up` skips elrs container if native; scan/sbom.
- **Provisioning**: bootstrap.sh (git clone + token-scrub) → provision.sh 9 phases (install.sh →
  udev → configure_hardware → **3b gen_unit_env/bridge/mongo** → 3c hostname → vtx → vision → cellular
  → verify → build → **8b web-token/sros2-ensure/native-elrs** → up → fleet_preflight). Fleet-clean:
  `/etc/nova/unit.env` keystone; P0 gates (SROS2 keystore + web token) or fresh Pi restart-loops.
- **Systemd units**: nova-peripheral-reconcile (udev oneshot), elrs-telemetry (enabled)/elrs-producers
  (disabled), nova-boot-link-timer (enabled), novaros-bt-agent (enabled).
- **Boot config**: config.txt (gpu_mem=256, watchdog, composite VTX overlay+enable_tvout+sdtv_mode=2),
  cmdline video=Composite-1:720x576i@50, swap 4GB, i2c/spi/serial on.

## 11. Current live state (this drone, 2026-08)
FC = **MicoAir743V2 running Betaflight** (not ArduPilot) → drone-control restart-loops (Betaflight speaks
MSP not MAVLink; enumerates as `Betaflight_...` so the ArduPilot glob misses it). ESP on direct port
(stable). SIM7600 present but sim-missing. Native ELRS live, uplink-only, ~13s cold-boot to link.
On branch `fleet-provisioning-boot` (commits 0c20a5d/2623c10/63de89b fleet; 2a07be5 downlink-removal),
pushed to github.com/SatyaNaiduQuickverse/novaros.

## 12. Known issues / gaps (found during this pass)
- FC is Betaflight, not ArduPilot → drone-control loops; needs re-flash to ArduPilot (or MSP backend).
- WiFi `Nova Robotics` (space) profile has route-metric **-1** (created after the metric sweep) — re-run
  set-metrics/install to stamp it 600.
- `nova-boot-link-timer` + `novaros-bt-agent` systemd units have **no in-repo installer** (hand-installed
  pointing at repo scripts) — a fleet-reproducibility gap.
- Cellular dispatcher header comment says 60s cooldown; code enforces 180s (code correct).
- Makefile `NOVA_IMAGES` list ≠ exactly what `build` produces; peripheral-bridge `PERIPH_DEVICE`
  interpolation quirk in the build target.
- 900 MHz uplink FHSS sync-loss unresolved (fix plan documented, not applied).
- P0 fleet gates (keystore/token generation in provisioning) closed on branch, not yet merged.

Cross-refs: memory files (MEMORY.md index), docs/FLEET_PROVISIONING_AND_BOOT.md,
docs/security/*, docs/API_REFERENCE.md, ~/nova_rf_captures/UPLINK_STRESS_REPORT.md.
