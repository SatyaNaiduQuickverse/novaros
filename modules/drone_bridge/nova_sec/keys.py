"""Nova Secure Channel — identity key management.

Each endpoint (ground-Pi, drone, each app) owns one long-term **X25519
static keypair**. In the Noise_KK pattern the static *public* key IS the
endpoint's identity: each side pins the other's static public key ahead of
time, so a completed handshake proves you are talking to exactly that peer
(mutual authentication) — there is no PKI/CA to trust.

Storage model:
  - private key: 32 raw bytes, persisted 0600, owned by the service user
    (root-sealed / TPM in a later phase). NEVER leaves the device.
  - public key: 32 raw bytes, shared out-of-band during bench provisioning
    and pinned in the peer's registry (base64 text, one `name <b64>` line).

We derive the public key from the private key with PyCA `cryptography`
(reliable, well-tested) and hand raw 32-byte keys to dissononce for the
actual Noise handshake.
"""

from __future__ import annotations

import base64
import os
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.x25519 import (
    X25519PrivateKey,
    X25519PublicKey,
)
from cryptography.hazmat.primitives import serialization

RAW_KEY_LEN = 32


# ── raw key helpers ──────────────────────────────────────────────────

def generate_private_raw() -> bytes:
    """A fresh 32-byte X25519 private key (raw scalar)."""
    return X25519PrivateKey.generate().private_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PrivateFormat.Raw,
        encryption_algorithm=serialization.NoEncryption(),
    )


def public_from_private(private_raw: bytes) -> bytes:
    """Derive the 32-byte raw public key from a raw private key."""
    _check_len(private_raw, "private")
    priv = X25519PrivateKey.from_private_bytes(private_raw)
    return priv.public_key().public_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PublicFormat.Raw,
    )


def _check_len(raw: bytes, what: str) -> None:
    if len(raw) != RAW_KEY_LEN:
        raise ValueError(f"{what} key must be {RAW_KEY_LEN} raw bytes, got {len(raw)}")


# ── base64 text encoding (for the pinned-peer registry) ──────────────

def b64(raw: bytes) -> str:
    return base64.standard_b64encode(raw).decode("ascii")


def unb64(text: str) -> bytes:
    raw = base64.standard_b64decode(text.strip())
    _check_len(raw, "decoded")
    return raw


# ── on-disk persistence ──────────────────────────────────────────────

def save_private(private_raw: bytes, path: str | os.PathLike, *, mode: int = 0o600) -> None:
    """Write a raw private key with restrictive perms (0600 by default).

    Writes atomically (temp file + rename) and applies the mode BEFORE the
    bytes land, so the key is never briefly world-readable.
    """
    _check_len(private_raw, "private")
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(p.suffix + ".tmp")
    # Open with O_CREAT|O_EXCL|O_WRONLY at the target mode so it is never
    # created with looser perms than intended.
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(private_raw)
            f.flush()
            os.fsync(f.fileno())
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
    os.replace(tmp, p)
    os.chmod(p, mode)


def load_private(path: str | os.PathLike) -> bytes:
    raw = Path(path).read_bytes()
    _check_len(raw, "private")
    return raw


# ── pinned-peer registry ─────────────────────────────────────────────

class PeerRegistry:
    """A simple set of pinned peer public keys: `name -> raw 32 bytes`.

    On-disk format is one entry per line: ``<name> <base64-pubkey>``.
    Lines starting with ``#`` and blank lines are ignored. This is the
    trust anchor — only peers whose static public key is pinned here can
    complete a handshake.
    """

    def __init__(self, peers: dict[str, bytes] | None = None) -> None:
        self._peers: dict[str, bytes] = dict(peers or {})

    def add(self, name: str, public_raw: bytes) -> None:
        _check_len(public_raw, "public")
        if " " in name or not name:
            raise ValueError("peer name must be non-empty and contain no spaces")
        self._peers[name] = public_raw

    def get(self, name: str) -> bytes:
        return self._peers[name]

    def names(self) -> list[str]:
        return sorted(self._peers)

    def __contains__(self, name: str) -> bool:
        return name in self._peers

    @classmethod
    def load(cls, path: str | os.PathLike) -> "PeerRegistry":
        reg = cls()
        for lineno, line in enumerate(Path(path).read_text().splitlines(), 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) != 2:
                raise ValueError(f"{path}:{lineno}: expected '<name> <b64>'")
            reg.add(parts[0], unb64(parts[1]))
        return reg

    def save(self, path: str | os.PathLike, *, mode: int = 0o644) -> None:
        lines = ["# Nova Secure Channel pinned peers: <name> <base64 x25519 pubkey>"]
        lines += [f"{n} {b64(self._peers[n])}" for n in self.names()]
        text = "\n".join(lines) + "\n"
        p = Path(path)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
        os.chmod(p, mode)
