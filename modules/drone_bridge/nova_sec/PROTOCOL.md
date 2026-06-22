# Nova Secure Channel (NSC) v1 — Protocol Specification

This is the **shared contract** every Nova endpoint implements: ground-Pi
and drone (Python, `nova_sec/`) and the apps (Kotlin, byte-compatible
port). Any two endpoints that implement this spec interoperate. Do not
change the wire layout without bumping the version in the prologue.

## 1. Goal & threat model

Provide a mutually-authenticated, confidential, integrity-protected,
replay-proof channel over an otherwise-untrusted reliable byte stream
(USB-AOA bulk pipe, Unix socket, TCP/fibre, or the BLE RPC stream).

Defends against: passive sniffing, active MITM, frame forgery/injection,
replay, and reorder — on every transport. It does **not** by itself defend
the ELRS RF link (a separate ExpressLRS-protocol concern) nor a root-level
host compromise (a hardware/secure-boot concern). NSC wraps the link
**below** the existing 0xCAFE mux / CRSF / BLE-RPC / fibre codecs, so those
wire formats and all functionality are unchanged.

## 2. Cryptographic suite

```
Noise_KK_25519_ChaChaPoly_BLAKE2s
```
- **KK** — both parties hold a static X25519 keypair and have pinned the
  other's static public key in advance. A completed handshake proves mutual
  identity. No CA/PKI.
- **25519** — X25519 ECDH.
- **ChaChaPoly** — ChaCha20-Poly1305 AEAD (RFC 8439), 16-byte tag.
- **BLAKE2s** — hash (32-byte digest).

Prologue (mixed into the handshake hash for downgrade/cross-protocol
resistance), exact bytes:
```
"Nova Secure Channel v1 / Noise_KK_25519_ChaChaPoly_BLAKE2s"   (US-ASCII, no NUL)
```

## 3. Identity & trust

Each endpoint owns one long-term **X25519 static keypair**. The static
**public key is the identity**. Trust is established by pinning: each side
stores the peer's static public key (32 raw bytes) provisioned out-of-band
on the bench. Private keys (32 raw bytes) are stored `0600`, owned by the
service user, and never leave the device (TPM-sealed in a later phase).

Registry format (`<name> <base64-pubkey>` per line, `#` comments):
```
# Nova Secure Channel pinned peers: <name> <base64 x25519 pubkey>
drone NdX3m62CpbIqZab8CpwlA05Xt94WZs9cH0NP1VNCHwE=
```

## 4. Roles (per link)

The party that **opens** the connection is the Noise **initiator**:

| Link (pair)                | Initiator        | Responder |
|----------------------------|------------------|-----------|
| AOA / USB (Pi ↔ novaos)    | tablet (novaos)  | ground-Pi |
| Unix socket (Pi ↔ novalinux)| novalinux       | ground-Pi |
| BLE RPC (Pi ↔ drone)       | ground-Pi (central) | drone  |
| Fibre / TCP (Pi ↔ drone)   | connector        | drone     |

## 5. Wire framing

All NSC messages — handshake and transport — are length-prefixed:
```
u16 length (big-endian)  ||  payload      (length = len(payload), 1..65535)
```
A zero length is illegal (framing error → close).

### 5.1 Handshake phase

KK is exactly **two** messages:
```
msg1  initiator → responder :  e, es, ss     (48 bytes payload: 32 ephemeral + 16 tag)
msg2  responder → initiator :  e, ee, se     (48 bytes payload: 32 ephemeral + 16 tag)
```
Each is sent as one length-prefixed frame. Handshake payloads are empty
(`b""`). After msg2 both sides call Noise `Split()` to derive two
CipherStates.

### 5.2 Transport phase

After the handshake, plaintext is split into chunks of at most
**65519** bytes (`65535 − 16` tag) and each chunk becomes one record:
```
u16 length (big-endian)  ||  ciphertext      (ciphertext = AEAD(chunk) = enc(chunk) || tag16)
```
- AEAD associated data (AD) is empty.
- Nonce is the Noise CipherState's implicit per-direction 64-bit counter,
  starting at 0 and incrementing by 1 per record. It is **not** transmitted.
- Because the transport is a reliable, ordered stream, the implicit counter
  gives **replay and reorder protection for free**: a replayed or reordered
  record decrypts under the wrong counter and fails authentication.

The receiver concatenates decrypted chunks back into the plaintext byte
stream and hands it to the upper codec (e.g. the 0xCAFE `FrameDecoder`),
which is unchanged.

## 6. Fail-closed policy (mandatory)

Any of the following MUST tear the connection down and fall back to the
transport's safe state (for control/RF that is the existing failsafe — the
RcKeeper streams throttle-min/disarm when the link goes quiet):
- handshake failure (wrong pinned key, bad prologue, malformed message),
- AEAD authentication failure (tamper / replay / reorder / wrong key),
- framing error (zero/over-length).

Never forward un-authenticated bytes to the control plane.

## 7. Sequence (KK)

```
initiator                         responder
  | --- u16 || msg1 (e,es,ss) ----->  |   read msg1
  | <-- u16 || msg2 (e,ee,se) ------  |   write msg2, Split()
  | read msg2, Split()                |
  |==== encrypted transport records (both directions) ====|
```

## 8. Implementation notes

- **Python (Pi, drone):** `nova_sec/` — `dissononce` for the Noise handshake
  + PyCA `cryptography` primitives; this package owns framing, fragmentation,
  key management, and the fail-closed wrapper. Deps pinned in `pyproject.toml`.
- **Kotlin (novaos, novalinux):** byte-compatible port using a vetted Noise-Java
  implementation configured for the identical suite. Validated by live interop
  against the Python side (handshakes are non-deterministic) plus the static
  primitive vectors in `test_vectors.json`.

## 9. Test vectors

`nova_sec/test_vectors.json` carries deterministic known-answer tests for the
primitives both languages must match (X25519 public-key derivation;
ChaCha20-Poly1305 encryption with fixed key/nonce/AD). Full-handshake
interop is validated live (ephemeral keys make handshakes non-deterministic).
