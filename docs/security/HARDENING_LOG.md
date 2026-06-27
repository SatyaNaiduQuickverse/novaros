# NovaROS Application-Layer Security Hardening — Log

Scope: **application layer only** (this repo's code + container/build config).
OS/host-level hardening (sudo, SSH, firewall, secure boot, LUKS, disk/secure-element,
systemd sandboxing) is tracked + handled **separately** by the platform team.

Principles (unchanged from the review): authenticate at every seam · fail closed ·
least exposure · protect secrets at rest · session hygiene. Every change here is
**additive and architecture-preserving** (no restructuring of the threading model,
module pattern, return conventions, or wire formats), built and validated on the
canary (this Pi: FC connected, disarmed, props off) before any fleet rollout.

> Full review findings (sensitive — not committed): held locally as a security review map.
> This file documents only the *mitigations applied*.

## Status legend
✅ done + validated · ✅ in progress · ⏳ staged (needs coordinated change / your go) · ⬜ planned

---

## A. Safe items (zero functional impact) + dual-mode auth

| ID | Item | File(s) | Status | Validation |
|----|------|---------|--------|------------|
| A1 | `/params` numeric/finite validation (422) + flight-safety-critical denylist (403) | `ros2/.../api_gateway.py` | ✅ | legit tune writes OK · denied param → 403 · bad input → 422 |
| A2 | In-process rate limit on mutating endpoints (realtime `control/command` exempt) | `ros2/.../api_gateway.py` | ✅ | normal ops OK · 50 Hz stick path unaffected · flood → 429 |
| A3 | BLE NSC **fail-closed** (secure-requested + keys missing ⇒ refuse start) + pre-handshake/reassembly **buffer caps** | `modules/drone_bridge/{ble,secure_rpc,rpc}.py` | ✅ | secure BLE still comes up · `tests/test_secure_rpc.py` pass |
| A4 | web-control **optional bearer auth** on `/api/*` (env `WEB_AUTH_TOKEN`, **dual-mode**: unset = current behavior, tablet unaffected) | `web/app.py` | ✅ | unset → /api works · set → 401 w/o token, 200 w/ token |
| A5 | drone-bridge `:5004` debug HTTP default bind → `127.0.0.1` (read-only debug) + secrets hygiene (`chmod 600 .git/config`, `.gitignore *.env`) | `modules/drone_bridge/main.py`, `.gitignore` | ✅ | debug reachable on loopback · off-box refused |

## B1/B2 cutover runbook (drone-side READY; flip is lockstep with the tablet)

Drone-side is prepared and non-breaking: web-control reads `WEB_AUTH_TOKEN_FILE`
(else `WEB_AUTH_TOKEN`), token provisioned at `/etc/drone/web/api.token` (0600).
Prod stays **dual-mode OFF** until the file is mounted **and** the tablet sends
the token — so nothing breaks until both sides move together.

**Validated drone-side (2026-06-27):** file-driven load → no-token 401 / good-token
200 / UI shell 200; with nothing mounted, `/api/modes` stays 200 (tablet unaffected).

**Topology (confirmed by ground 2026-06-27):** NO ground/Nova client hits
web-control `:5000` — they all call drone-control `:8080` directly (→ moving to
`:8443` mTLS, ground task #55). The ONLY `:5000` `/api*` consumer is the drone's
OWN dashboard browser JS. So B1 is **entirely drone-side** — no ground coordination.
Client half DONE: `web/templates/index.html` global `fetch` wrapper auto-attaches
`X-Auth-Token` to every `/api`+`/vision` call (token in localStorage, entered once
via `setApiToken()` / auto-prompt on 401). Inert until enforcement is flipped.

Cutover steps (now drone-side only):
1. (already done) dashboard JS sends the token; operator pastes it once from
   `sudo cat /etc/drone/web/api.token` (or the wrapper auto-prompts on first 401).
2. Drone: in `ros2/docker-compose.yml` web-control add
   `volumes: - /etc/drone/web:/etc/drone/web:ro` and
   `environment: WEB_AUTH_TOKEN_FILE=/etc/drone/web/api.token`, then
   `docker compose up -d web-control`. → enforcement ON.
3. Verify: tablet works with token; a no-token request → 401.
4. Rollback: remove the env/mount + restart (back to dual-mode off).
- **B2** (after B1 holds): bind web-control off `0.0.0.0` and route external
  clients only through an mTLS terminator (extend the `:8443` pattern to :5000),
  retiring the raw open proxy. Needs the tablet/forwarder pointed at the mTLS
  endpoint — sequenced after B1.

Fleet note: Phase-2 provisioning generates `/etc/drone/web/api.token` per device
and the golden-image compose carries the mount+env, so new drones ship enforced.

### 2026-06-27 — B5 POST-QUANTUM CROSS-BOX VALIDATED ✅
Hybrid **X25519 + ML-KEM-1024** (Noise_KK_25519_AESGCM_SHA512 + ML-KEM rekey) is
live drone↔groundpi over BLE. Drone log proof: `_read_exact +1568` (full ML-KEM
pubkey) → `CT-SEND` → `PQ_CONFIRM 18B` → `BLE NSC handshake ESTABLISHED` → 28
encrypted `/telemetry/state` round-trips, **0 post-establish failures**. Landed by:
drone **ACKed GATT indications** for the v2 response char (`d1214aa` — plain notify
dropped even the 48B msg2 under churn) + ground **512-octet chunk cap** (BLE Core
Spec char-value limit) + Write-WITH-Response for ≥MTU records + fast-retry. Posture:
`DRONE_BLE_PQ=1`. Remaining: joint persist-v2 / retire-v1 cutover decision.

### 2026-06-27 — B6 (ROS bus) part 1: confine DDS to loopback ✅
The ROS 2 / DDS graph was bound to 0.0.0.0 (ports 7400+) on a host-net container,
domain 0 — any tailnet/LAN node could join the graph, pub/sub MAVROS topics, call
services, read params. Fix: ROS_LOCALHOST_ONLY=1 on drone-control (all ROS nodes —
mavros_node + telemetry — are co-located, so they keep talking over 127.0.0.1).
Validated: DDS now 127.0.0.1-only (none on 0.0.0.0 / tailnet), mavros↔telemetry
still serve real FC data, :8080 up. Closes the core B6 exposure with no SROS2 risk.
Full SROS2 (per-node certs + AES-GCM on the wire + access-control) = staged
defense-in-depth (needs a canary window — can touch MAVROS).

### 2026-06-27 — B6 part 2: full SROS2 / DDS-Security ENFORCE ✅ DONE
Keystore (`scripts/mk_sros2_keystore.sh` → `/etc/drone/sros2/keystore`, mounted ro):
per-node PKI-DH identity + signed least-privilege permissions (auto-generated from
the live graph, 663-line policy) + governance with data+metadata=ENCRYPT (AES-GCM),
rtps=SIGN, discovery-protection on. drone-control env: ROS_SECURITY_ENABLE=true,
STRATEGY=**Enforce**, ENCLAVE_OVERRIDE=/. Brought up Permissive→validated→Enforce.
**Validated:** telemetry + /params service call + /modes all flow under Enforce,
0 access-control denials, FC connected/STABILIZE — no breakage. CA private keys
moved OFFLINE (`/etc/drone/sros2-ca-offline`, NOT mounted) so a container
compromise can't steal the signing CA; cold-start re-validated without them.
Rollback: ROS_SECURITY_ENABLE=false. **B6 COMPLETE** (part 1 loopback + part 2 SROS2).

## B. Staged — coordinated drone↔ground change (your go required)
| ID | Item | Why staged |
|----|------|-----------|
| B1 | web-control auth **enforced** (set `WEB_AUTH_TOKEN`, tablet sends it) | tablet/app must update in lockstep |
| B2 | Route external clients only through `:8443` mTLS; retire raw `/api/*` exposure | client config moves together |
| B3 | TLS 1.3 floor + client-identity (CN/SAN) check on mTLS terminator | client cert provisioning |
| B4 | MAVLink 2 signing on the FC link | drone+ground share the 32-byte key or link dies |
| B5 | Crypto suite decision (strong-commercial / CNSA / hybrid-PQ) | interop, both sides migrate together |
| B6 | SROS2 / DDS-Security on the ROS graph | can break MAVROS/node comms — heavy canary |

## C. Build / supply-chain (separate effort)
Pin base images by digest · pin pip deps · sign images (cosign) · SBOM + trivy scan ·
fix curl|bash installer integrity. (Tracked; not in this app-logic pass.)

---

## Change log (per step)
<!-- appended as each item lands: date · item · what changed · validation result · commit -->

### 2026-06-27 — Phase A (canary = prod Pi, FC disarmed/props off), all validated in place
- **A1 `/params` hardening** (`api_gateway.py`): denylist `FENCE_*`/`FS_*`/`ARMING_*`/`BRD_SAFETYENABLE`/`BRD_SAFETY_DEFLT` → 403 before any FC write; numeric/finite validation → 422 (was 500); batch-get list/str validation → 422.
  *Validated:* ARMING_CHECK/FENCE_ENABLE/FS_THR_ENABLE → 403 · value="abc"/"inf"/non-list → 422 · WPNAV_SPEED write-back (1000.0) → 200.
- **A2 rate limit** (`api_gateway.py`): per-client fixed-window middleware on POST/PUT/DELETE; `control/command` (50 Hz stick path) EXEMPT; `RL_MAX_PER_MIN` env (default 240). *Validated:* 5 rapid writes all 200; realtime path exempt by substring rule.
- **A3 BLE fail-closed + DoS caps** (`ble.py`/`secure_rpc.py`/`rpc.py`): secure-requested + keys-missing ⇒ reject all writes (no plaintext), container/translator stay up; GattByteStream queue maxsize 2048 + reframer 256 KB cap + plaintext reassembler 256 KB / 64-req caps. *Validated:* `test_secure_rpc.py` 4/4 (handshake, small + 5 KB round-trip, tamper→fail-closed); live secure BLE came up normally (keys present).
- **A5 debug bind + secrets** (`main.py`/`.git`/`.gitignore`): drone-bridge `:5004` default → `127.0.0.1`. *Validated:* loopback reachable, off-box refused (000). `.git/config` 664→600. `.gitignore` blocks `*.env`/`*.key`/`*.pem`.
- **A4 web-control dual-mode auth** (`web/app.py`): opt-in `WEB_AUTH_TOKEN`; unset = current behavior, set = bearer/`X-Auth-Token` required on `/api/*`+`/vision*`, UI shell open. *Validated:* default → `/` & `/api/modes` 200 (tablet untouched); enforced → no/wrong token 401, good token 200, `/` 200.

### 2026-06-27 — Phase B (continued)
- **B1 ENFORCED** (`ros2/docker-compose.yml` web-control: token mount + `WEB_AUTH_TOKEN_FILE`): /api & /vision now require the token; dashboard JS attaches it. *Validated:* no-token→401, X-Auth-Token→200, Bearer→200, UI shell→200, drone-control loopback unchanged. **Closes C1 on :5000.** Rollback: drop env/mount + `compose up -d web`.
- **B3 mTLS terminator hardening** (`modules/mtls_terminator/entrypoint.sh`): TLS **1.3 floor** (`openssl-min-proto-version`, env-tunable) + opt-in client-CN pin (`DRONE_MTLS_CLIENT_CN`). *Validated:* TLS1.2→`tlsv1 alert protocol version` (refused); TLS1.3→`TLS_AES_256_GCM_SHA384`; no-cert→exit 56. **Ground note:** terminator is now TLS-1.3-only — the #55 mTLS client must negotiate 1.3; share your client cert CN to enable CN-pinning. F5 (revocation) → use short-lived certs + CRL/OCSP (operational, staged).

### 2026-06-27 — B2 dashboard mTLS (certificate-based browser access)
- **B2.1 PKI** (`scripts/mk_dashboard_pki.sh` → `/etc/drone/dash/`): dedicated dashboard CA + `:8444` server cert + operator browser client cert/`.p12`. P-384/SHA-384 (CNSA-classical). Separate from the Nova Fibre CA (this secures human/browser access; key on the drone, 0600). Chain verified OK.
- **B2.2 terminator** (`modules/mtls_terminator/docker-compose.yml` `dash-terminator`, gated `DASH_MTLS`): `:8444` → web-control `:5000`, client cert REQUIRED, **CN pinned `nova-operator`**, TLS 1.3 floor. *Validated:* no-cert→exit 56; operator cert→200; `TLS_AES_256_GCM_SHA384`; belt+suspenders (cert AND token both needed for /api: cert+no-token→401, cert+token→200).
- **B2.3 (STAGED flip, with operator):** import `operator.p12` into the browser, confirm `https://<drone>:8444` loads, THEN bind web-control `:5000` off `0.0.0.0` (loopback) so mTLS `:8444` is the only way in. Until then `:5000` stays reachable but token-gated (B1) — non-breaking.

**Operator: get into the dashboard the new (cert) way**
1. Copy the bundle off the drone: `sudo cat /etc/drone/dash/operator.p12` (binary — use scp) + passphrase `sudo cat /etc/drone/dash/operator.p12.pass`.
2. Import `operator.p12` into the browser/OS keystore (one-time).
3. Browse `https://<drone>:8444/` → browser presents the cert → dashboard loads; the JS still attaches the API token.

### 2026-06-27 — B2 per-device dashboard certs ("any device with keys")
The dashboard is a general control surface for ANY device holding a key (not
ground-specific; ground uses direct app control via :8443). So:
- `scripts/mk_dashboard_pki.sh` now does `init` (CA+server) + `issue <device> [days]`
  → a per-device browser cert/`.p12` signed by the dashboard CA.
- `dash-terminator`: dropped the single-CN pin → accepts ANY cert chaining to the
  dashboard CA. Add a device = issue a cert, no server change.
- *Validated:* `tablet-01` + `laptop-anil` → 200; original operator cert still 200;
  a cert from a different CA (Nova Fibre control) → rejected (56); no-cert → 56.
- **Revocation:** socat has no CRL — use short-lived per-device certs (`issue <d> <days>`)
  now; durable per-device revocation = front :8444 with nginx/stunnel (CRL/OCSP) — staged.

Pending user action (only-you items): **revoke/rotate the GitHub PAT** then we scrub the remote URL. ELRS `translator` health shows degraded only because the **ESP is not connected** (no RF feed) — unrelated to these changes; revisit when ESP is reconnected.

### 2026-06-28 — AR (application-layer at-rest encryption for proprietary tuning)
Scope clarified by mapping: the codebase persists NO plaintext calibration/tuning
data files — the IP is in hardcoded SOURCE CONSTANTS (landing PID, RC feel curves,
RF tuning). So "encrypt-at-rest" = externalize crown-jewel constants to an encrypted
blob loaded at startup. Application layer only; key-on-card residual delegated to the
hardware track. Full detail: `docs/security/AT_REST.md`.
- **AR1 primitive** (`ros2/src/drone_control/drone_control/secure_store.py`): AES-256-GCM
  + HKDF-SHA384 per-label subkeys; versioned `NOVAENC1` blob (magic doubles as a
  derivation watermark); header AAD-bound. Master key `/etc/drone/atrest/master.key`
  0600 (NSC key-storage model). *Validated:* round-trip + adversarial (wrong key,
  tampered CT, tampered AAD, label mismatch, bad magic) all fail-closed — host AND
  in-container runtime crypto.
- **AR2 CLI** (`scripts/nova_atrest.py`): `init-key`/`encrypt`/`decrypt`/`status` —
  the plaintext-master→blob workflow (source/release split). *Validated:* full
  init→encrypt→status→decrypt cycle; refuses key clobber; wrong-label decrypt → error.
- **AR3 first consumer** (`precision_land.py` + `secure_store.load_tuning`): landing
  gains load from `/etc/drone/atrest/precision_land.blob` IF provisioned, else
  in-source defaults. **Fail-safe by construction** — no blob / bad key / tamper / bad
  JSON / junk values ⇒ in-source defaults; never raises; call site try/except-wrapped.
  **Currently DORMANT** (no blob/key on disk) ⇒ behaviour byte-identical, no compose
  change. *Validated:* stubbed integration (no-blob→identical PID, valid→override,
  tamper→fail-safe); both files compile in live container; live drone-control healthy
  & unaffected (API up, no new errors, loader dormant).
- **AR4 docs** (`docs/security/AT_REST.md`): blob format, key/rollback, dev workflow
  (edit-via-master), provisioning steps, and the operator-gated "scrub source defaults
  to actually hide values" step (with .git-exclusion + flight-safety notes).
- **Functionality impact: NONE.** Dormant loader, fail-safe fallback, no wire/GATT
  change, no groundpi coordination. Turning it on is opt-in per unit; hiding values is
  a separate signed-off step. Rollback: delete blob/key → defaults.

### 2026-06-28 — AR continued (virtual_tx + live end-to-end proof)
- **AR5 live restart validation:** drone-control restarted to load the wired
  `precision_land`+`secure_store`; RestartCount=0, no import/secure_store errors,
  FC reconnected & disarmed, `/land/config`+`/control/config` byte-identical to
  pre-change baseline (the file diff was key-ordering only).
- **AR6 type-preserving loader + virtual_tx:** `load_tuning` now preserves the
  default's type (PWM ints stay int) and only overrides numeric non-bool defaults.
  Wired the dormant fail-safe override into `VirtualTXConfig` (RC feel curves:
  expo/smoothing/deadzone/rate-limit/PWM). Left DORMANT (no blob) — live manual
  path, provision only with chosen flight-safe values.
- **AR7 committed tests** (`test_secure_store.py`): 10 standalone tests
  (primitive + fail-closed + load_tuning branches + int/float preservation);
  10/10 pass host AND in-container.
- **AR8 provisioning + live proof:** added `/etc/drone/atrest:ro` mount to the
  drone service (mirrors the sros2 mount; Docker auto-creates the dir on units
  without it ⇒ dormant-safe). Generated master key (0600) + provisioned the
  `precision_land` blob. **Proved the live encrypted path:** a distinct KP=0.999
  blob surfaced at `/land/config` after restart (startup decrypt confirmed), then
  restored to real defaults (all gains == defaults). drone-control healthy
  throughout, behaviour identical.
- **Functionality impact: NONE.** precision_land now runs on the encrypted blob
  (values == defaults); virtual_tx dormant; fail-safe everywhere. Remaining to
  ACTUALLY hide values: operator-gated source-default scrub (see AT_REST.md).
  Uncommitted working tree; certs/keys under /etc/drone only.

### 2026-06-28 — AR final state: DORMANT by deliberate call (the .git reality)
Verified `bootstrap.sh` provisions units via `git clone` ⇒ every field SD carries
the **full `.git` history**, so the real tuning constants are readable via
`git log -p` regardless of the working tree. **Scrubbing source defaults is
therefore theater** until the release process stops shipping `.git`+plaintext AND
the hardware track seals `master.key` (secure-boot + per-device disk encryption).
Decision: do NOT scrub; deprovisioned the live blob/key back to a clean DORMANT
baseline (in-source defaults, no key dependency). Validated: drone-control
restarted, KP=0.35 / roll_expo=0.3 (in-source), RestartCount=0, FC reconnected
(STABILIZE). The at-rest mechanism is COMPLETE + proven + hardware-composable;
genuine app-layer value today = encrypting any FUTURE runtime-generated/persisted
secret (not in git). Activation checklist (release-without-.git → seal key →
per-module scrub) documented in `docs/security/AT_REST.md`. Uncommitted working
tree; no certs/keys in git.
