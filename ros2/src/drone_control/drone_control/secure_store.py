"""Nova at-rest encryption — AES-256-GCM data-at-rest for proprietary blobs.

Application-layer encryption-at-rest for sensitive on-device data (sensor
calibration, RF/link tuning constants, control-tuning tables). Same crypto
suite as the Nova Secure Channel (AES-256-GCM + HKDF-SHA384, PyCA
`cryptography`) and the same key-storage model as the NSC identity keys: a
single 32-byte master key sealed 0600 under /etc/drone, decoupled from the
data blobs themselves.

Threat model (application layer ONLY — be honest about the ceiling):
  - Stops: anyone who copies the DATA blobs without the master key (e.g. a
    competitor who images the source tree / a container layer / a backup, or
    reads the card but not the root-only key dir) gets ciphertext, not values.
  - Does NOT stop: an attacker with root who reads BOTH the blob and the
    0600 master key off the same card. That residual ("even root can't") is
    delegated to the separate hardware track (Pi-5 secure-boot OTP +
    per-device disk key), which protects this very master key. This module is
    the application-layer half that composes with it.

Blob format (all big-endian); the header is AEAD-authenticated (AAD), so any
tampering — including renaming the logical label — fails decryption:

    MAGIC   8   b"NOVAENC1"   load-bearing watermark constant (derivation proof)
    VER     1   0x01
    NLEN    1   len(name)
    NAME    NLEN  ascii logical label  -> HKDF info, domain separation
    SALT    16  random per encryption -> HKDF salt
    NONCE   12  random per encryption -> AES-GCM nonce
    CT      ..  AES-256-GCM ciphertext || 16-byte tag

    subkey = HKDF-SHA384(IKM=master, salt=SALT, info=b"nova-atrest-v1|"+NAME, L=32)
    AAD    = MAGIC..NONCE (the whole header)
"""
from __future__ import annotations

import json
import logging
import math
import os
from pathlib import Path

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives import hashes

MAGIC = b"NOVAENC1"          # also a courtroom watermark: a clone carrying our
VERSION = 1                  # encrypted data must reproduce these bytes verbatim.
HKDF_INFO_PREFIX = b"nova-atrest-v1|"
_SALT_LEN = 16
_NONCE_LEN = 12
_MASTER_LEN = 32
_HEADER_FIXED = len(MAGIC) + 1 + 1   # magic + ver + nlen

DEFAULT_KEY_FILE = "/etc/drone/atrest/master.key"


class AtRestError(Exception):
    """Encrypt/decrypt or key-handling failure (fail-closed)."""


# ── master key ───────────────────────────────────────────────────────

def key_file_path(path: str | os.PathLike | None = None) -> Path:
    return Path(path or os.environ.get("NOVA_ATREST_KEY_FILE", DEFAULT_KEY_FILE))


def generate_master_key(path: str | os.PathLike | None = None, *, mode: int = 0o600) -> Path:
    """Create a fresh 32-byte master key, 0600, atomically. Refuses to clobber."""
    p = key_file_path(path)
    if p.exists():
        raise AtRestError(f"master key already exists at {p} (refusing to overwrite)")
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(p.suffix + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(os.urandom(_MASTER_LEN))
            f.flush()
            os.fsync(f.fileno())
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise
    os.replace(tmp, p)
    os.chmod(p, mode)
    return p


def load_master_key(path: str | os.PathLike | None = None) -> bytes:
    p = key_file_path(path)
    try:
        raw = p.read_bytes()
    except FileNotFoundError as e:
        raise AtRestError(f"master key not found at {p} (run: nova-atrest init-key)") from e
    if len(raw) != _MASTER_LEN:
        raise AtRestError(f"master key at {p} must be {_MASTER_LEN} bytes, got {len(raw)}")
    return raw


# ── core encrypt / decrypt ───────────────────────────────────────────

def _subkey(master: bytes, salt: bytes, name: bytes) -> bytes:
    return HKDF(
        algorithm=hashes.SHA384(), length=32, salt=salt,
        info=HKDF_INFO_PREFIX + name,
    ).derive(master)


def encrypt(plaintext: bytes, name: str, *, master: bytes | None = None) -> bytes:
    """Encrypt `plaintext` under logical label `name`; returns a self-framed blob."""
    name_b = name.encode("ascii")
    if not 0 < len(name_b) <= 255:
        raise AtRestError("name must be 1..255 ascii bytes")
    if master is None:
        master = load_master_key()
    salt = os.urandom(_SALT_LEN)
    nonce = os.urandom(_NONCE_LEN)
    header = MAGIC + bytes([VERSION, len(name_b)]) + name_b + salt + nonce
    ct = AESGCM(_subkey(master, salt, name_b)).encrypt(nonce, plaintext, header)
    return header + ct


def decrypt(blob: bytes, *, expected_name: str | None = None,
            master: bytes | None = None) -> bytes:
    """Decrypt a blob produced by encrypt(). Fail-closed on any mismatch."""
    if blob[:len(MAGIC)] != MAGIC:
        raise AtRestError("bad magic — not a Nova at-rest blob")
    off = len(MAGIC)
    ver, nlen = blob[off], blob[off + 1]
    if ver != VERSION:
        raise AtRestError(f"unsupported blob version {ver}")
    off += 2
    name_b = blob[off:off + nlen]
    off += nlen
    salt = blob[off:off + _SALT_LEN]; off += _SALT_LEN
    nonce = blob[off:off + _NONCE_LEN]; off += _NONCE_LEN
    if len(salt) != _SALT_LEN or len(nonce) != _NONCE_LEN:
        raise AtRestError("truncated blob header")
    if expected_name is not None and name_b != expected_name.encode("ascii"):
        raise AtRestError(f"label mismatch: blob is {name_b!r}, expected {expected_name!r}")
    header = blob[:off]
    ct = blob[off:]
    if master is None:
        master = load_master_key()
    try:
        return AESGCM(_subkey(master, salt, name_b)).decrypt(nonce, ct, header)
    except InvalidTag as e:
        raise AtRestError("decrypt failed: wrong key or tampered blob") from e


# ── file convenience (atomic write) ──────────────────────────────────

def encrypt_file(src: str | os.PathLike, dst: str | os.PathLike, name: str,
                 *, master: bytes | None = None) -> None:
    blob = encrypt(Path(src).read_bytes(), name, master=master)
    p = Path(dst)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(p.suffix + ".tmp")
    tmp.write_bytes(blob)
    os.replace(tmp, p)


def load(blob_path: str | os.PathLike, *, expected_name: str | None = None,
         master: bytes | None = None) -> bytes:
    """Read + decrypt a blob file into RAM. The on-startup entrypoint for apps."""
    return decrypt(Path(blob_path).read_bytes(), expected_name=expected_name, master=master)


# ── tuning-override loader (fail-SAFE; never affects flight) ──────────

_log = logging.getLogger("nova.secure_store")


def default_blob_path(label: str) -> Path:
    """Where the encrypted blob for `label` lives by default.

    Override per-label with $NOVA_TUNING_BLOB_<LABEL> (label upper-cased), else
    <key dir>/<label>.blob (i.e. /etc/drone/atrest/<label>.blob).
    """
    env = os.environ.get(f"NOVA_TUNING_BLOB_{label.upper()}")
    if env:
        return Path(env)
    return key_file_path().parent / f"{label}.blob"


def load_tuning(label: str, defaults: dict, *,
                blob_path: str | os.PathLike | None = None,
                key_file: str | os.PathLike | None = None) -> dict:
    """Return `defaults` overridden by the encrypted blob for `label`, if present.

    FAIL-SAFE BY CONSTRUCTION — this never raises and never changes behaviour
    unless a valid blob is provisioned:
      * no blob on disk (the default state)  -> returns dict(defaults) unchanged
      * no master key / tampered / bad JSON  -> returns dict(defaults) unchanged
    Only keys already in `defaults` are honoured, and only finite numeric
    values; everything else is ignored. So a missing/broken/half-provisioned
    blob can never ground the drone or feed it junk — it falls back to exactly
    the in-source constants.
    """
    out = dict(defaults)
    try:
        p = Path(blob_path) if blob_path is not None else default_blob_path(label)
        if not p.exists():
            return out  # dormant: nothing provisioned -> in-source defaults
        plaintext = decrypt(p.read_bytes(), expected_name=label,
                            master=load_master_key(key_file))
        obj = json.loads(plaintext)
        if not isinstance(obj, dict):
            raise AtRestError("blob payload is not a JSON object")
        applied = 0
        for k, v in obj.items():
            if k not in defaults:
                continue
            dv = defaults[k]
            # only override numeric (non-bool) defaults, with finite numeric values
            if isinstance(dv, bool) or not isinstance(dv, (int, float)):
                continue
            if isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v):
                continue
            out[k] = type(dv)(v)   # preserve the default's type (int stays int)
            applied += 1
        _log.info("secure_store: %r — applied %d encrypted tuning override(s)", label, applied)
        return out
    except Exception as e:  # noqa: BLE001 — fail-safe is the whole point
        _log.warning("secure_store: %r — using in-source defaults (%s)", label, e)
        return dict(defaults)
