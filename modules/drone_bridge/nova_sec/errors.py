"""Nova Secure Channel — exception hierarchy.

Every failure mode is an exception so the integration layer can adopt a
strict FAIL-CLOSED policy: any handshake failure, authentication failure,
or framing error MUST tear the connection down and fall back to the
transport's safe state (for control/RF that means the existing failsafe).
Never pass un-authenticated bytes through to the control plane.
"""

from __future__ import annotations


class NovaSecError(Exception):
    """Base class for all Nova Secure Channel errors."""


class HandshakeError(NovaSecError):
    """The Noise_KK handshake failed — wrong pinned peer key, malformed
    handshake message, wrong protocol/prologue, or out-of-order step."""


class DecryptError(NovaSecError):
    """An AEAD record failed authentication — tampered, replayed, reordered,
    or sent under the wrong key. Treat as hostile; close the channel."""


class FramingError(NovaSecError):
    """A length-prefixed frame was malformed (zero length, over-length)."""


class NotEstablishedError(NovaSecError):
    """encrypt()/decrypt() was called before the handshake completed."""
