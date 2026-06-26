"""Nova Secure Channel v2 — post-quantum layer (B5).

Hybrid X25519 + ML-KEM-1024 (FIPS 203). This module is the PQ primitive +
transcript-bound rekey ONLY; the session flow (exchange MLKEM_PUBKEY/MLKEM_CT,
PQ_CONFIRM-or-fail-closed) lives in secure_rpc once both sides interop-test.

Library: PyCA `cryptography` native ML-KEM (>=45, OpenSSL >=3.5). Python↔Python
link (drone↔groundpi) — no liboqs / BouncyCastle here (those are the app links).

Contract (mirrored in groundpi + docs/security/b5_test_vectors.json):
  rekey: okm = HKDF-SHA384(salt=h_noise, IKM=ss_mlkem, info=b"Nova PQ rekey v1", L=64)
         k_i2r = okm[0:32]   k_r2i = okm[32:64]   (transport nonces reset to 0)
  Salt = the Noise handshake hash h_noise → binds the transcript (anti-substitution).
"""
from __future__ import annotations

from cryptography.hazmat.primitives.asymmetric import mlkem
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives import hashes

PQ_REKEY_INFO = b"Nova PQ rekey v1"
# Sent by BOTH sides under the new k' immediately after rekey; if a peer's
# confirm doesn't decrypt+match, the session dies fail-closed.
PQ_CONFIRM = b"nova-pq-confirm-v1"

# ML-KEM-1024 (FIPS 203) wire sizes — used to frame/validate the v2 exchange.
MLKEM_PUBKEY_LEN = 1568
MLKEM_CT_LEN     = 1568
MLKEM_SS_LEN     = 32


def mlkem_generate() -> mlkem.MLKEM1024PrivateKey:
    """Ephemeral ML-KEM-1024 keypair (PQ forward secrecy — one per connection)."""
    return mlkem.MLKEM1024PrivateKey.generate()


def mlkem_public_bytes(priv: mlkem.MLKEM1024PrivateKey) -> bytes:
    return priv.public_key().public_bytes_raw()


def mlkem_encapsulate(peer_pub_raw: bytes) -> tuple[bytes, bytes]:
    """Encapsulate to the peer's ML-KEM public key → (ciphertext, shared_secret)."""
    if len(peer_pub_raw) != MLKEM_PUBKEY_LEN:
        raise ValueError(f"ML-KEM pubkey must be {MLKEM_PUBKEY_LEN}B, got {len(peer_pub_raw)}")
    pub = mlkem.MLKEM1024PublicKey.from_public_bytes(peer_pub_raw)
    ss, ct = pub.encapsulate()                     # PyCA returns (shared_secret, ciphertext)
    return ct, ss


def mlkem_decapsulate(priv: mlkem.MLKEM1024PrivateKey, ct: bytes) -> bytes:
    if len(ct) != MLKEM_CT_LEN:
        raise ValueError(f"ML-KEM ciphertext must be {MLKEM_CT_LEN}B, got {len(ct)}")
    return priv.decapsulate(ct)


def pq_rekey(h_noise: bytes, ss_mlkem: bytes) -> tuple[bytes, bytes]:
    """Derive the v2 transport keys from the Noise handshake hash + ML-KEM secret.

    Returns (k_i2r, k_r2i) — initiator→responder and responder→initiator AES-256
    keys. Both sides reset transport nonces to 0 after applying this.
    """
    if len(ss_mlkem) != MLKEM_SS_LEN:
        raise ValueError(f"ML-KEM shared secret must be {MLKEM_SS_LEN}B, got {len(ss_mlkem)}")
    okm = HKDF(
        algorithm=hashes.SHA384(), length=64, salt=h_noise, info=PQ_REKEY_INFO,
    ).derive(ss_mlkem)
    return okm[:32], okm[32:]
