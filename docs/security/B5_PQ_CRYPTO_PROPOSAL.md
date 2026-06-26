# B5 — Post-Quantum / CNSA-2.0 Crypto Upgrade

## ✅ RATIFIED 2026-06-27 (drone ↔ groundpi) — final spec
- **Option A** (additive PQ rekey after the audited Noise_KK handshake).
- **Suite / prologue v2 (byte-exact):** `Nova Secure Channel v2 / Noise_KK_25519_AESGCM_SHA512 + MLKEM1024-rekey`.
  - Handshake: **Noise_KK_25519_AESGCM_SHA512** (SHA-384 isn't a legal Noise hash; SHA-512 ≥384-bit, CNSA-fine).
  - PQ rekey: **HKDF-SHA384(salt=h_noise, IKM=ss_mlkem, info="Nova PQ rekey v1", L=64)** → `k_i2r=okm[0:32]`, `k_r2i=okm[32:64]`, nonces reset 0. (Salt = Noise handshake hash `h_noise` → binds the transcript, closes substitution.)
- **KEM:** ephemeral **ML-KEM-1024** (FIPS 203), PQ forward secrecy. Sizes pub/ct=1568B, ss=32B, seed=64B.
- **Lib (this link is Python↔Python):** **PyCA `cryptography` native ML-KEM** (≥45, OpenSSL ≥3.5) — **no liboqs, no BouncyCastle here.** (Validated: `cryptography.hazmat.primitives.asymmetric.mlkem.MLKEM1024PrivateKey`; `pub.encapsulate()->(ss32,ct1568)`; `priv.decapsulate(ct)->ss32`; round-trip OK on OpenSSL 3.5+.) BouncyCastle is for the groundpi↔app (Kotlin) links — **phase 2**.
- **FIPS:** not CMVP-gated; correct CNSA-2.0 algorithms now behind a provider seam so a validated module can drop in later.
- **Flow:** transport up → init→resp `MLKEM_PUBKEY`(1568B) → resp→init `MLKEM_CT`(1568B) → both rekey → `PQ_CONFIRM` under k′ or **fail-closed**. v2 advertised; either side lacking it → stay v1 (no silent downgrade once both require v2).
- **Latency:** one-time at connect only; steady-state stays AES-256-GCM (HW-accel on Pi 5). BLE: drop inter-fragment pacing for the ~3 KB PQ records (fewer larger writes at MTU 517) so setup stays snappy. No per-command change.
- **Interop vectors:** `docs/security/b5_test_vectors.json` (mirrored both repos) — library-agnostic HKDF-SHA384 rekey vector + ML-KEM-1024 against NIST FIPS-203 KAT.
- **Rollout:** both build behind a v2 flag → unit+KAT+transcript vector → cross-box bench interop (props off, disarmed) → flip v2-required together → retire v1. Reversible, lockstep.

---

Status (original): **DRAFT for ground ratification.** This is the contract both sides must
implement byte-identically (like 2B's PROTOCOL.md + test_vectors.json). Nothing
is implemented yet — implementation follows agreement + vetted-lib selection +
interop test. Version-flagged + lockstep rollout (never one-sided).

## Goal
Bring the control-plane crypto to the genuine "military-grade" bar: **CNSA 2.0**
(quantum-resistant) — defeating *harvest-now-decrypt-later*. Current suite
(`Noise_KK_25519_ChaChaPoly_BLAKE2s`) is strong commercial but classical-only and
not on the NSA list.

## Target primitives (CNSA-2.0-aligned)
- **Key establishment:** hybrid **X25519 + ML-KEM-1024** (FIPS 203). Hybrid =
  keep classical X25519 *and* add PQ, so security holds if either survives.
- **AEAD:** **AES-256-GCM** (FIPS-approved; replaces ChaCha20-Poly1305).
- **Hash/KDF:** **SHA-384 / HKDF-SHA-384** (replaces BLAKE2s).
- **Signatures/identity:** static keys stay pinned (KK trust model); optional
  **ML-DSA-87** identity later if full CNSA-2.0 signatures are required.

## Construction — two options (pick with ground)
- **Option A (recommended, lowest-risk): authenticated Noise_KK + PQ rekey.**
  Keep the existing Noise_KK handshake (proven mutual auth + FS + static pinning,
  ChaCha→**switch to AESGCM/SHA-384** variant). Immediately after it establishes,
  each side generates an ephemeral **ML-KEM-1024** keypair, exchanges encaps
  *inside* the encrypted tunnel, and mixes the PQ shared secret into a transport
  **rekey**: `k' = HKDF-SHA384(k_noise ‖ ss_mlkem, "Nova PQ rekey v1")`. Adds PQ
  confidentiality without redesigning the auth handshake. Smallest blast radius.
- **Option B (purist): full PQNoise / hybrid handshake** (`Noise_pqKK`-style with
  the `hfs` hybrid modifier). Cleaner theoretically, larger rewrite both sides,
  fewer maintained libs.

Drone recommends **A**: it reuses the audited Noise_KK we already interop-tested,
and the PQ layer is an additive, independently-testable rekey.

## Wire/format (Option A sketch — to finalize with ground)
- Prologue v2 (byte-exact): `Nova Secure Channel v2 / Noise_KK_25519_AESGCM_SHA384 + MLKEM1024-rekey`.
- After Noise transport is up, first two records carry: initiator→responder
  `MLKEM_PUBKEY` (1568 B), responder→initiator `MLKEM_CT` (1568 B). Both u16-len
  framed (existing framing). Then both derive `k'` and switch; a `PQ_CONFIRM`
  record (fixed plaintext) under `k'` proves both sides rekeyed → else fail-closed.
- Versioned: peers advertise v2; if either lacks it → stay v1 (no silent downgrade
  once both are provisioned v2-required).

## Library path (production-grade — NOT kyber-py)
- **Drone (Python):** `oqs-python` over **liboqs** (constant-time, widely used) OR
  **cryptography ≥ 44** built on **OpenSSL ≥ 3.5** (native ML-KEM). Pin + vendor
  test vectors. (Probed 2026-06-27: current image = cryptography 43, no ML-KEM,
  no liboqs → a dependency add is required.)
- **Ground (Kotlin):** **BouncyCastle** ML-KEM (FIPS 203).
- AES-256-GCM / SHA-384 / HKDF: already in PyCA `cryptography` + BouncyCastle.
- **Interop test vectors:** ML-KEM-1024 KAT + a full hybrid-rekey transcript,
  checked into both repos (mirrors 2B's `test_vectors.json`).

## FIPS decision (OPEN — affects lib choice)
- "Military-strength" (default assumed): liboqs / OpenSSL-3.5 ML-KEM — audited,
  not formally CMVP-validated.
- "Must pass FIPS 140-3 accreditation": ML-KEM must come from a **FIPS-validated
  module** (limited availability today) → constrains both sides, heavier. Confirm
  if procurement requires this.

## Rollout (lockstep, reversible)
1. Ratify this spec with ground; pick Option A/B + the vetted libs.
2. Both sides implement behind a `v2` flag; unit + KAT tests.
3. Cross-box interop test (drone↔ground) on the bench, props off.
4. Flip `v2-required` on both sides together; v1 retired.

## Open decisions for ground + operator
- [ ] Option A vs B
- [ ] FIPS-140-3 validation required? (drives lib)
- [ ] Drone lib: oqs-python(liboqs) vs cryptography≥44/OpenSSL3.5
- [ ] Confirm AES-256-GCM/SHA-384 transport (vs keeping ChaChaPoly + PQ rekey only)
- [ ] Ground confirms BouncyCastle ML-KEM available in their build
