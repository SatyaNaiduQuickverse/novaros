# At-rest encryption (SEC-AR) — protecting proprietary tuning in the field

Application-layer AES-256-GCM encryption for the proprietary constants that are
the real IP in a unit a competitor can buy: control/landing tuning, RC feel
curves, RF link tuning. Same crypto suite as the Nova Secure Channel
(AES-256-GCM + HKDF-SHA384, PyCA `cryptography`); same key-storage model as the
NSC identity keys (a single `0600` master key under `/etc/drone`).

## Honest threat model (read this first)

This is the **application-layer half**. With it:

* **Stops** anyone who copies the *code/data without the master key* — a
  competitor who pulls the source tree, a Docker layer, or a backup gets
  ciphertext, not your gains.
* **Does NOT stop** an attacker with root who reads BOTH the blob AND the
  `0600` master key off the same card. That residual ("even root can't") is
  delegated to the **separate hardware track** (Pi-5 secure-boot OTP +
  per-device disk key), which is what protects this master key. The two
  compose: at-rest hides the IP from casual copying *today*; the hardware track
  seals the key *later*. Neither alone is "military-grade against root"; both
  together approach it.

## What shipped

| Piece | Path | Role |
|---|---|---|
| Primitive | `ros2/src/drone_control/drone_control/secure_store.py` | AES-256-GCM encrypt/decrypt, HKDF-SHA384 per-label subkeys, `load_tuning()` fail-safe **type-preserving** loader (int stays int) |
| CLI | `scripts/nova_atrest.py` | `init-key` / `encrypt` / `decrypt` / `status` (operator workflow) |
| Tests | `ros2/src/drone_control/drone_control/test_secure_store.py` | 10 standalone tests (primitive + fail-closed + load_tuning branches + type preservation); runs under `pytest` or directly |
| Consumer 1 | `precision_land.py` | landing PID/threshold gains load from `precision_land.blob` if provisioned, else in-source defaults |
| Consumer 2 | `virtual_tx.py` | RC feel curves (expo/smoothing/deadzone/rate-limit/PWM) load from `virtual_tx.blob` if provisioned, else dataclass defaults |
| Mount | `ros2/docker-compose.yml` (drone) | `/etc/drone/atrest:ro` — key+blobs visible to the container; dormant (defaults) if the dir/blob is absent |

### Blob format (`NOVAENC1`)

```
MAGIC 8  b"NOVAENC1"   <- load-bearing watermark constant (derivation proof in court)
VER   1  0x01
NLEN  1  len(label)
NAME  NLEN  ascii label   -> HKDF info (domain separation) + AAD
SALT  16  random          -> HKDF salt
NONCE 12  random          -> AES-GCM nonce
CT    ..  AES-256-GCM ciphertext||tag

subkey = HKDF-SHA384(IKM=master, salt=SALT, info=b"nova-atrest-v1|"+NAME, L=32)
AAD    = the whole header (MAGIC..NONCE)  -> tamper/rename fails decryption
```

The `NOVAENC1` magic is intentionally a watermark: any clone that carries our
encrypted data must reproduce these bytes verbatim — courtroom-usable evidence
of copying.

## Key handling

* Master key: `/etc/drone/atrest/master.key`, `0600`, 32 random bytes. Override
  with `$NOVA_ATREST_KEY_FILE`.
* **NEVER commit the master key or any plaintext master file.** They live only
  under `/etc/drone` (like the NSC/TLS keys) — outside git and outside the
  shipped image.
* **Back the master key up** off the unit. Losing it = unrecoverable blobs.
* Rollback at any time: delete the blob (and/or key) → the app falls back to
  in-source defaults. Nothing breaks.

## Fail-safe guarantee (why this can't affect flight)

`secure_store.load_tuning(label, defaults)` **never raises and never changes
behaviour unless a valid blob is provisioned**:

* no blob on disk (default state) → returns `defaults` unchanged
* missing key / tampered blob / bad JSON / wrong label → returns `defaults`
* only keys already in `defaults`, finite & numeric, are honoured (bool / NaN /
  inf / unknown keys are dropped)

So a missing, broken, or half-provisioned blob can never ground the drone or
feed it junk — it falls back to exactly the in-source constants. The
`precision_land` call site is additionally wrapped in `try/except`.

## Developer workflow (stays normal)

Source of truth is always plaintext and Claude/you edit it normally. Protection
is a packaging step, never applied to the working tree.

```
plaintext MASTER (edited normally, kept OUT of the shipped image)
    │  nova-atrest encrypt
    ▼
encrypted BLOB (NOVAENC1...) on the unit → app decrypts into RAM at startup
```

Change a provisioned value:

```bash
# decrypt for editing
scripts/nova_atrest.py decrypt /etc/drone/atrest/precision_land.blob \
    --name precision_land > /tmp/pl.json
$EDITOR /tmp/pl.json
# re-encrypt and restart the container
scripts/nova_atrest.py encrypt /tmp/pl.json precision_land \
    --out /etc/drone/atrest/precision_land.blob
shred -u /tmp/pl.json
docker restart drone-control
```

## Provisioning a unit (opt-in)

The `/etc/drone/atrest:ro` mount is already in `ros2/docker-compose.yml`. On a
unit with no key/blob, Docker auto-creates the empty dir and the loader stays
dormant (defaults) — so the mount is safe everywhere. To turn it on for a label
(e.g. `precision_land`):

1. `sudo scripts/nova_atrest.py --key-file /etc/drone/atrest/master.key init-key`
2. Write the real values to a plaintext master kept under `/etc/drone/atrest`
   (root-only, off the shipped image), e.g.
   `{"KP":0.35,"KI":0.08,"KD":0.15,"I_LIMIT":0.3, ...}`
3. `sudo scripts/nova_atrest.py --key-file /etc/drone/atrest/master.key encrypt <master.json> precision_land --out /etc/drone/atrest/precision_land.blob`
4. `sudo shred -u <master.json>` then `docker restart drone-control`.

> **State on the dev/prod Pi (2026-06-28):** left **DORMANT** (no key/blob on
> disk) — in-source defaults in force, no key dependency. The live encrypted
> path WAS proven end-to-end first (a temporary `KP=0.999` blob surfaced at
> `/land/config` after restart, then restored, then deprovisioned), so the
> mechanism is validated; it is intentionally not left active. See "Why dormant
> — and what makes it real" below.

## Why dormant — and what makes it real (the honest limit)

The mechanism is complete and proven, but it is **left dormant because, on its
own at the application layer, it cannot yet hide anything** — and provisioning a
blob that merely mirrors source would add a key dependency for zero protection.
The blocker is concrete and was verified:

* **Field units ship via `git clone`** (`bootstrap.sh` → `~/novaros`), so every
  unit's SD carries the **full `.git` history**. A competitor with the SD reads
  the real tuning values straight from `git log -p` regardless of what the
  working tree says. **Scrubbing the source defaults is therefore theater until
  the release process stops shipping `.git`** (and the plaintext masters).
* Even with `.git` stripped, the AES key (`master.key`) sits on the same SD. It
  only becomes a real secret once the **hardware track** seals it (Pi-5
  secure-boot OTP + per-device disk encryption). Until then, root reads key +
  blob together.

This is the same honest ceiling stated at the top: **application-layer
encryption can't hide on-device code/constants from someone with the SD** — that
is the hardware/OS track's job. So at-rest is delivered as a **ready,
hardware-composable foundation**, not active theater.

### Where at-rest DOES give real application-layer protection today

* Any value **generated at runtime and persisted to disk** that is NOT in
  source/`.git` — e.g. on-device learned calibration, field-captured tuning,
  cached secrets. There are none today (tuning is in source), but the moment a
  feature writes such data, wrap it with `secure_store` and it is genuinely
  protected (the secret is the value, and the value was never in git).
* The `NOVAENC1` magic + per-unit blobs remain court-usable derivation
  watermarks.

### Activation checklist (do these to convert mechanism → real protection)

1. **[release/OS track]** Ship field units WITHOUT `.git` and WITHOUT plaintext
   `*.master.json` (clean export / squashed image / tarball, not `git clone`).
2. **[hardware track]** Seal `master.key` via Pi-5 secure-boot + per-device disk
   encryption so root on a cloned SD can't read it.
3. **[then, per module, with sign-off]** Scrub the in-source defaults to *safe,
   flyable* placeholders; keep real values only in the blob + off-image master.
   `precision_land` (opt-in, gentle) is the safe first candidate; `virtual_tx`
   is the live manual path — scrub only the feel curves (expo/smoothing/
   deadzone/rate-limit), keep structural/safety fields, and bench-validate the
   unprovisioned fallback before fielding.

Until (1) and (2) exist, scrubbing/provisioning is intentionally NOT done.

## Validation performed (2026-06-28)

* Primitive: round-trip + adversarial (wrong key, tampered ciphertext, tampered
  AAD/header, label mismatch, bad magic) all fail-closed — host + in-container.
* `test_secure_store.py`: 10/10 pass on host AND in the container runtime,
  including `load_tuning` (no-blob→defaults, override, tamper→defaults, wrong
  key→defaults, junk dropped, missing key→defaults) and int/float type
  preservation.
* `precision_land` + `virtual_tx` integration (stubbed real code path): no
  blob→identical defaults; valid blob→overrides applied; tampered→fail-safe;
  PWM ints preserved as int.
* Both modules + `secure_store` compile in the live `drone-control` runtime.
* **Live restart validation:** drone-control restarted, RestartCount=0, no
  import/secure_store errors, FC reconnected & disarmed, `/land/config` and
  `/control/config` byte-identical to the pre-change baseline.
* **Live end-to-end encrypted-path proof:** `/etc/drone/atrest` mount added,
  `precision_land` provisioned; a distinct `KP=0.999` blob surfaced live at
  `/land/config` (proving startup decrypt), then restored to defaults
  (all gains == defaults). Behaviour identical throughout.
