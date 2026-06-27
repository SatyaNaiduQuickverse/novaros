# Code / IP protection — research, decisions, and what's next

Consolidated findings from the 2026-06-28 code-protection research (110-agent
cited deep-research run) + the defense-edge deployment model, the honest threat
model for NovaROS, and the right-sized plan. Companion to
[`AT_REST.md`](AT_REST.md) (the one piece built so far) and
[`HARDENING_LOG.md`](HARDENING_LOG.md).

---

## The one-line truth

A competitor can buy a unit and gets full root + the SD card. **Perfect on-device
code secrecy is impossible at the application layer** — every software-only
obfuscation studied is defeatable, and our units currently ship full source +
`.git` via `git clone`. The only thing that *actually* stops cloning is the
**hardware track** (Pi-5 secure boot + per-device disk encryption). Everything
else raises cost or carries legal risk; none of it is a wall.

## Research findings (cited, 25/25 verified)

- **C++ OLLVM obfuscation is programmatically defeatable** — control-flow
  flattening recovered via symbolic execution (Quarkslab; `ollvm-unflattener`,
  D810). Raises cost, not a secret-keeper.
- **PyArmor / `.pyc` obfuscation is recoverable** — bytecode dumped + decompiled
  (`PyArmor-Unpacker`, static unpackers for v8/v9). Anyone who can *run* it can
  extract it. → Cython→stripped `.so` is the stronger Python option, *but only
  if you ship the `.so` instead of the source* (see "Why Cython is blocked").
- **Raspberry Pi 5 secure boot is the load-bearing anchor** — `rpi-sb-provisioner`
  fuses the public-key hash into OTP, verifies the boot chain, and derives a
  **per-device disk key tied to the silicon**, so a cloned SD won't run/read on
  another unit. This is the single most effective anti-clone measure for this
  platform.
- **On-Pi-5 TEE/OP-TEE is NOT viable** — BCM2712 lacks a secure memory
  controller; TF-A v2.11 Pi5 port is explicitly "not secure." Confidential logic
  needs an external secure element/TPM or must move off-device. (We're not
  moving off-device — it's an edge drone that must fly offline.)
- **Legal**: copyright protects *expression, not algorithms* — control/RF-tuning
  logic must rest on **trade secret + selective patents**. Shipping a product can
  destroy trade-secret status for anything reverse-engineerable. EU grants a
  narrow interoperability-decompilation right but **forbids using it to build a
  "substantially similar" clone**. US EULA anti-RE clauses are unsettled (worth
  including as deterrent). Patent the *detectable* inventions; trade-secret the
  *hidden* ones. (India / police-procurement specifics → get counsel.)
- **Watermarks/birthmarks** give court-usable derivation evidence. Our
  `NOVAENC1` magic + NSC prologue constants are natural load-bearing watermarks a
  clone must carry verbatim.

## How real military/defense edge systems do it (reference model)

Designed around "**assume captured**":
- **Deployment**: trusted-facility provisioning (keys fused, image signed, device
  personalized) — *never* field source-pull. Immutable signed/measured boot +
  `dm-verity` read-only rootfs. Binaries only, no source/`.git`. Anti-tamper is a
  formal program requirement; the top tier adds active **zeroization** (erase
  keys on intrusion — Type-1 crypto gear).
- **Maintenance**: A/B signed OTA with rollback, remote attestation (TPM boot
  quote), staged fleet rollout, remote wipe/kill.
- **Logging (DDIL-aware)**: store-and-forward (buffer encrypted locally, sync on
  reconnect), **tamper-evident hash-chained audit logs**, black-box/mission
  recorder, redaction of secrets/CPI at source, encrypted-at-rest with a
  hardware-sealed key.
- **IP**: compartmentalize CPI into an enclave or off-device; obfuscation/signing
  as cost-raisers only; per-unit identity + revocation.

NovaROS sits at the **COTS commercial-edge tier** (Pi + Docker + ArduPilot) —
appropriate for police/public-safety. Type-1 anti-tamper / custom silicon is
overkill. The realistic target is "ruggedized commercial-edge best practice,"
and the gap from today is exactly the release/OS + hardware tracks.

## Why Cython (and source-scrub) are blocked today

`bootstrap.sh` provisions field units via `git clone` → every SD carries the
**full `.git` history**, so the real source/constants are readable with
`git log -p` regardless of the working tree. Therefore:
- **Compiling to `.so` is pointless** until the release process ships *compiled
  artifacts only* (no `.py`, no `.git`).
- **Scrubbing source defaults is theater** for the same reason.

→ The single highest-leverage change for *all* application-layer code protection
is the **release-packaging change** (immutable, no-source, no-`.git` image),
which is a release/OS-track item.

---

## Decisions made (2026-06-28)

- **Built**: application-layer at-rest encryption (`secure_store` + CLI + tests +
  `precision_land`/`virtual_tx` wiring + compose mount). Proven live, then left
  **dormant** — see [`AT_REST.md`](AT_REST.md). Genuine value *today* = encrypting
  any FUTURE runtime-persisted secret (not in git); full value when the hardware
  track seals the key.
- **Did NOT do**: Cython, symbol-strip, white-box, anti-tamper self-checks,
  app node-locking, defense-grade logging — all **disproportionate** for this
  stage/threat, and Cython specifically is blocked by the packaging issue above.
- **Stance**: code-hiding has sharply diminishing returns from here. The remaining
  real value is link/data security (largely done) + the hardware track.

## What's next (right-sized, by leverage-per-effort)

1. **Hardware track — Pi-5 secure boot + per-device disk encryption.** The ONE
   thing that actually stops cloning; mostly configuration (`rpi-sb-provisioner`),
   not custom dev. Retroactively makes at-rest, no-source images, and the `.git`
   exposure all moot. *(Owner's separate hardware/OS track.)*
2. **Legal — cheap, high-deterrence.** Trade-secret hygiene, EULA with anti-RE
   clauses, patent the detectable inventions. No engineering. *(Needs counsel;
   India/police-procurement jurisdiction.)*
3. **Architectural moat (free, ongoing).** Continuous updates + calibration/RF
   data + brand/certification. A cloned snapshot rots; the fleet improves.

## Deferred / blocked (revisit only if a contract requires it)

- **Release packaging**: ship immutable, no-source, no-`.git` images + A/B signed
  OTA. *Prerequisite that unblocks Cython + source-scrub.*
- **Cython** crown-jewel `.py`→stripped `.so`; symbol stripping. *(After
  packaging change.)*
- **At-rest activation**: per-module source scrub + provisioning. *(After
  packaging + hardware key sealing — checklist in `AT_REST.md`.)*
- **Defense-grade logging**: store-and-forward + tamper-evident audit + redaction.
  *(Buildable now, but premature for current scale.)*
- **External secure element / off-device CPU for CPI** — only if requirements grow.

## Carry-over (unrelated to code protection)

- GitHub PAT revoke (owner).
- B4 Option A: FC UART + pymavlink signing proxy (hardware).
- B2 dashboard cert import (operator) → then close `:5000` to loopback.
