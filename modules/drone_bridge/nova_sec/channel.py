"""Nova Secure Channel (NSC) v1 — the cryptographic core.

Suite: **Noise_KK_25519_ChaChaPoly_BLAKE2s**
  - KK     : both sides hold a static X25519 keypair and have the other's
             static public key pinned in advance -> mutual authentication
             + forward secrecy. No CA/PKI.
  - 25519  : X25519 Diffie-Hellman.
  - ChaCha20-Poly1305 : AEAD record encryption.
  - BLAKE2s: hash.

The Noise handshake + AEAD come from the vetted `dissononce` library on top
of PyCA `cryptography` primitives. This module owns the *non-crypto*
plumbing: the two-step KK driver, the length-prefixed record framing with
fragmentation, replay/reorder rejection (inherent in the Noise nonce over a
reliable ordered stream), and a strict FAIL-CLOSED policy.

Placement: NSC wraps a reliable, ordered byte stream (USB-AOA bulk pipe,
Unix socket, TCP, or the BLE RPC stream) *below* the existing 0xCAFE / CRSF
/ RPC codecs. After the handshake, [encrypt]/[RecordReader.feed] turn the
link into a transparent encrypted pipe — the upper layers see the exact
same plaintext bytes they do today, so wire formats and functionality are
unchanged.

Wire framing (big-endian):
  handshake msg : u16 length || noise_handshake_message
  transport rec : u16 length || aead_ciphertext   (ciphertext = chunk||tag16)
Both phases share the same u16 length prefix; the phase is driven by the
state machine (KK is exactly two handshake messages).
"""

from __future__ import annotations

import logging as _logging
import os as _os

_clog = _logging.getLogger("drone_bridge.nova_sec.channel")
_CDBG = _os.environ.get("NOVA_PQ_DEBUG", "") not in ("", "0", "false", "False")

from dissononce.processing.impl.handshakestate import HandshakeState
from dissononce.processing.impl.symmetricstate import SymmetricState
from dissononce.processing.impl.cipherstate import CipherState
from dissononce.processing.handshakepatterns.interactive.KK import (
    KKHandshakePattern,
)
from dissononce.cipher.chachapoly import ChaChaPolyCipher
from dissononce.cipher.aesgcm import AESGCMCipher
from dissononce.hash.blake2s import Blake2sHash
from dissononce.hash.sha512 import SHA512Hash
from dissononce.dh.x25519.x25519 import X25519DH
from dissononce.dh.x25519.keypair import KeyPair
from dissononce.dh.x25519.public import PublicKey
from dissononce.dh.x25519.private import PrivateKey
from dissononce.exceptions.decrypt import DecryptFailedException

from . import keys
from .errors import (
    DecryptError,
    FramingError,
    HandshakeError,
    NotEstablishedError,
)

# Suite name is bound into the handshake hash as the Noise `prologue`, so a
# downgrade/cross-protocol attempt changes the transcript hash and the
# handshake fails. Bump the version suffix on any wire-breaking change.
NSC_PROLOGUE = b"Nova Secure Channel v1 / Noise_KK_25519_ChaChaPoly_BLAKE2s"
# v2 (B5): AES-256-GCM + SHA-512 Noise suite, with an additive ML-KEM-1024 rekey
# applied AFTER the handshake (see secure_stream._pq_handshake / pq.pq_rekey).
# SHA-512 (not SHA-384 — not a legal Noise hash) keeps the handshake ≥384-bit.
NSC_PROLOGUE_V2 = b"Nova Secure Channel v2 / Noise_KK_25519_AESGCM_SHA512 + MLKEM1024-rekey"

LEN_PREFIX = 2                      # u16 big-endian length prefix
MAX_FRAME = 0xFFFF                  # u16 ceiling
TAG_LEN = 16                        # Poly1305 tag
MAX_RECORD_PLAINTEXT = MAX_FRAME - TAG_LEN  # 65519 plaintext bytes per record


def _new_handshake_state() -> HandshakeState:
    return HandshakeState(
        SymmetricState(CipherState(ChaChaPolyCipher()), Blake2sHash()),
        X25519DH(),
    )


def _new_handshake_state_v2() -> HandshakeState:
    return HandshakeState(
        SymmetricState(CipherState(AESGCMCipher()), SHA512Hash()),
        X25519DH(),
    )


class NovaSecureChannel:
    """One end of a Noise_KK secure channel.

    Usage (initiator):
        ch = NovaSecureChannel(local_private_raw=..., remote_public_raw=...,
                               initiator=True)
        send(ch.start())                 # -> handshake msg1
        ch.feed(recv())                  # consume msg2 -> established
        send(ch.encrypt(b"...plaintext..."))
        reader = RecordReader(ch)
        plaintext = reader.feed(recv())

    Usage (responder): symmetric, but ch.start() returns None and the first
    ch.feed(msg1) returns msg2 to send.
    """

    def __init__(
        self,
        *,
        local_private_raw: bytes,
        remote_public_raw: bytes,
        initiator: bool,
        prologue: bytes | None = None,
        pq: bool = False,
    ) -> None:
        keys._check_len(local_private_raw, "local private")
        keys._check_len(remote_public_raw, "remote public")
        self._initiator = initiator
        self._established = False
        self._cs_send: CipherState | None = None
        self._cs_recv: CipherState | None = None
        self._started = False
        self._pq = pq
        self._handshake_hash: bytes | None = None
        if prologue is None:
            prologue = NSC_PROLOGUE_V2 if pq else NSC_PROLOGUE

        local_public_raw = keys.public_from_private(local_private_raw)
        s = KeyPair(PublicKey(local_public_raw), PrivateKey(local_private_raw))
        rs = PublicKey(remote_public_raw)

        self._hs = _new_handshake_state_v2() if pq else _new_handshake_state()
        try:
            self._hs.initialize(KKHandshakePattern(), initiator, prologue, s=s, rs=rs)
        except Exception as e:  # noqa: BLE001
            raise HandshakeError(f"handshake init failed: {e}") from e

    # ── handshake ────────────────────────────────────────────────────

    @property
    def established(self) -> bool:
        return self._established

    @property
    def is_initiator(self) -> bool:
        return self._initiator

    @property
    def is_initiator(self) -> bool:
        return self._initiator

    def start(self) -> bytes | None:
        """Begin the handshake. Initiator returns msg1 to send; responder
        returns None (it waits for msg1, then replies via feed())."""
        if self._started:
            raise HandshakeError("start() called twice")
        self._started = True
        if not self._initiator:
            return None
        return self._write_hs()

    def feed(self, message: bytes) -> bytes | None:
        """Consume one inbound handshake message. Returns an outbound reply
        to send, or None. Sets `established` when transport keys are ready."""
        if self._established:
            raise HandshakeError("feed() after handshake already established")
        if not self._started:
            # Allow a responder to skip an explicit start().
            self._started = True
        try:
            result = self._hs.read_message(bytes(message), bytearray())
        except Exception as e:  # noqa: BLE001
            raise HandshakeError(f"handshake read failed: {e}") from e
        if result is not None:
            # We just read the final message (initiator reading msg2).
            self._split(result)
            return None
        # Responder has read msg1 and must now write msg2.
        if not self._initiator:
            return self._write_hs()
        return None

    def _write_hs(self) -> bytes:
        buf = bytearray()
        try:
            result = self._hs.write_message(b"", buf)
        except Exception as e:  # noqa: BLE001
            raise HandshakeError(f"handshake write failed: {e}") from e
        if result is not None:
            # Final message written (responder writing msg2).
            self._split(result)
        return _frame(bytes(buf))

    def _split(self, cs_pair) -> None:
        # Noise convention: split()[0] = initiator->responder cipher,
        #                   split()[1] = responder->initiator cipher.
        c_i2r, c_r2i = cs_pair
        if self._initiator:
            self._cs_send, self._cs_recv = c_i2r, c_r2i
        else:
            self._cs_send, self._cs_recv = c_r2i, c_i2r
        self._established = True
        # Capture the Noise handshake hash now (binds the full transcript). Used
        # as the HKDF salt for the v2 PQ rekey so the PQ secret is tied to this
        # exact authenticated handshake (anti-substitution).
        try:
            self._handshake_hash = self._hs._symmetricstate.get_handshake_hash()
        except Exception:  # noqa: BLE001
            self._handshake_hash = None

    @property
    def is_pq(self) -> bool:
        return self._pq

    @property
    def handshake_hash(self) -> bytes | None:
        return self._handshake_hash

    def pq_rekey(self, ss_mlkem: bytes) -> None:
        """v2: fold the ML-KEM shared secret into the transport keys, bound to
        the Noise handshake hash. Replaces both cipherstate keys (nonces reset to
        0 via Noise InitializeKey). Idempotent per session — called once, after
        the PQ encaps/decaps exchange. Fail-closed if the handshake hash is absent."""
        from . import pq as _pq  # lazy: keeps v1 import-clean without ML-KEM
        if not self._established or self._cs_send is None or self._cs_recv is None:
            raise NotEstablishedError("pq_rekey before handshake completed")
        if self._handshake_hash is None:
            raise HandshakeError("pq_rekey: no handshake hash available")
        k_i2r, k_r2i = _pq.pq_rekey(self._handshake_hash, ss_mlkem)
        send, recv = (k_i2r, k_r2i) if self._initiator else (k_r2i, k_i2r)
        self._cs_send.initialize_key(send)
        self._cs_recv.initialize_key(recv)

    # ── transport record layer ───────────────────────────────────────

    def encrypt(self, plaintext: bytes) -> bytes:
        """Encrypt a plaintext byte run into one or more framed AEAD records.
        Splits at MAX_RECORD_PLAINTEXT so any size (incl. 64 KiB AOA frames)
        is supported. Returns the concatenated wire bytes ready to send."""
        if not self._established or self._cs_send is None:
            raise NotEstablishedError("encrypt() before handshake completed")
        out = bytearray()
        for i in range(0, len(plaintext), MAX_RECORD_PLAINTEXT):
            chunk = plaintext[i : i + MAX_RECORD_PLAINTEXT]
            ct = self._cs_send.encrypt_with_ad(b"", bytes(chunk))
            out += _frame(ct)
        return bytes(out)

    def _decrypt_record(self, ciphertext: bytes) -> bytes:
        if not self._established or self._cs_recv is None:
            raise NotEstablishedError("decrypt before handshake completed")
        try:
            return self._cs_recv.decrypt_with_ad(b"", ciphertext)
        except DecryptFailedException as e:
            raise DecryptError("record authentication failed (tamper/replay/reorder)") from e
        except Exception as e:  # noqa: BLE001
            raise DecryptError(f"record decryption error: {e}") from e


def _frame(payload: bytes) -> bytes:
    if len(payload) > MAX_FRAME:
        raise FramingError(f"frame too large: {len(payload)} > {MAX_FRAME}")
    return len(payload).to_bytes(LEN_PREFIX, "big") + payload


class RecordReader:
    """Streaming de-framer + decryptor for the transport phase.

    Feed it raw bytes as they arrive off the wire; it buffers partial
    records and returns the concatenated decrypted plaintext for every
    *complete* record. Any authentication failure raises DecryptError —
    the caller MUST close the connection (fail-closed).
    """

    def __init__(self, channel: NovaSecureChannel) -> None:
        self._ch = channel
        self._buf = bytearray()

    def feed(self, data: bytes) -> bytes:
        self._buf += data
        out = bytearray()
        while True:
            if len(self._buf) < LEN_PREFIX:
                break
            length = int.from_bytes(self._buf[:LEN_PREFIX], "big")
            if length == 0:
                raise FramingError("zero-length record")
            end = LEN_PREFIX + length
            if len(self._buf) < end:
                if _CDBG:
                    _clog.warning("PQ-DBG RecordReader WAIT len-prefix=%d have=%d (head=%s)",
                                  length, len(self._buf), bytes(self._buf[:4]).hex())
                break
            ciphertext = bytes(self._buf[LEN_PREFIX:end])
            del self._buf[:end]
            out += self._ch._decrypt_record(ciphertext)
        return bytes(out)


class HandshakeReader:
    """Streaming de-framer for handshake messages (length-prefixed). Returns
    one complete handshake message per call, or None if more bytes are
    needed. Used by an integration that reads a continuous stream."""

    def __init__(self) -> None:
        self._buf = bytearray()

    def feed(self, data: bytes) -> bytes | None:
        self._buf += data
        if len(self._buf) < LEN_PREFIX:
            return None
        length = int.from_bytes(self._buf[:LEN_PREFIX], "big")
        end = LEN_PREFIX + length
        if len(self._buf) < end:
            return None
        msg = bytes(self._buf[LEN_PREFIX:end])
        del self._buf[:end]
        return msg

    def remaining(self) -> bytes:
        """Bytes buffered past the last complete handshake message. The peer
        may coalesce the first transport record into the same read as the
        final handshake message (happens over real USB/TCP); those bytes
        belong to the record stream and MUST be handed to a RecordReader once
        the handshake completes, or every subsequent record desyncs."""
        out = bytes(self._buf)
        self._buf.clear()
        return out
