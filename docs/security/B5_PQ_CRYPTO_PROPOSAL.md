# B5 — Post-Quantum / CNSA-2.0 Crypto Upgrade — PROPOSAL (drone-side draft)

Status: **DRAFT for ground ratification.** This is the contract both sides must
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
