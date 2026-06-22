"""Nova Secure Channel (NSC) — mutually-authenticated, encrypted, replay-proof
transport wrapper shared by every Nova endpoint (ground-Pi, drone, apps).

See PROTOCOL.md for the on-wire specification. The crypto suite is
Noise_KK_25519_ChaChaPoly_BLAKE2s; this package is the Python reference
implementation (ground-Pi + drone). The apps carry a byte-compatible Kotlin
implementation validated against the same test vectors.
"""

from __future__ import annotations

from .channel import (
    NovaSecureChannel,
    RecordReader,
    HandshakeReader,
    NSC_PROLOGUE,
    MAX_RECORD_PLAINTEXT,
)
from .secure_stream import SecureStream, AsyncByteTransport
from .keys import (
    PeerRegistry,
    generate_private_raw,
    public_from_private,
    save_private,
    load_private,
    b64,
    unb64,
)
from .errors import (
    NovaSecError,
    HandshakeError,
    DecryptError,
    FramingError,
    NotEstablishedError,
)

__all__ = [
    "NovaSecureChannel",
    "RecordReader",
    "HandshakeReader",
    "NSC_PROLOGUE",
    "MAX_RECORD_PLAINTEXT",
    "SecureStream",
    "AsyncByteTransport",
    "PeerRegistry",
    "generate_private_raw",
    "public_from_private",
    "save_private",
    "load_private",
    "b64",
    "unb64",
    "NovaSecError",
    "HandshakeError",
    "DecryptError",
    "FramingError",
    "NotEstablishedError",
]
