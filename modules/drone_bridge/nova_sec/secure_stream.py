"""Nova Secure Channel — generic async stream wrapper.

[SecureStream] turns any reliable, ordered, async duplex byte transport into
a mutually-authenticated, encrypted, replay-proof one by running the NSC
handshake on connect and then transparently encrypting/decrypting. The inner
transport only needs three async methods:

    async def read(self) -> bytes      # next chunk; b"" on transient timeout
    async def write(self, data: bytes) -> None
    async def close(self) -> None

This is exactly the contract of groundpi's AOA transport (aoa.bridge.AoaTransport),
the local RADIO socket, the BLE RPC stream, and the fibre stream — so the same
wrapper secures every pair. It sits BELOW the existing codecs (0xCAFE mux, CRSF,
RPC), so after [establish] the upper layers see the identical plaintext byte
stream they do today — functionality and wire formats are unchanged.

FAIL-CLOSED: any handshake or record authentication failure raises; the caller
must drop the connection (for control/RF that falls back to the existing
failsafe). Un-authenticated bytes are never surfaced.
"""

from __future__ import annotations

import asyncio
import hashlib
import logging
import os
from typing import Protocol

from .channel import HandshakeReader, NovaSecureChannel, RecordReader
from .errors import NotEstablishedError

_log = logging.getLogger("drone_bridge.nova_sec.secure_stream")
# Bench-only interop diagnostics for the B5 v2 PQ exchange (NOVA_PQ_DEBUG=1).
# Logs the transcript hash + sha256 prefixes of the split keys / PQ records so
# both impls can be byte-diffed without dumping raw key material.
_PQ_DEBUG = os.environ.get("NOVA_PQ_DEBUG", "") not in ("", "0", "false", "False")


def _hp(b) -> str:
    return hashlib.sha256(bytes(b)).hexdigest()[:16] if b else "none"


class AsyncByteTransport(Protocol):
    """The minimal duplex async byte stream SecureStream wraps."""

    async def read(self) -> bytes: ...
    async def write(self, data: bytes) -> None: ...
    async def close(self) -> None: ...


class SecureStream:
    """Wraps [inner] with the Nova Secure Channel [channel]. Call [establish]
    once (it runs the Noise_KK handshake), then use [read]/[write] exactly like
    the inner transport — they carry plaintext while the wire carries ciphertext.
    """

    def __init__(self, inner: AsyncByteTransport, channel: NovaSecureChannel) -> None:
        self._inner = inner
        self._ch = channel
        self._reader = RecordReader(channel)
        self._hs_reader = HandshakeReader()
        # Plaintext from record bytes the peer coalesced into the same read as
        # the final handshake message; surfaced by the first read() after
        # establish() (see HandshakeReader.remaining()).
        self._carry = b""

    @property
    def established(self) -> bool:
        return self._ch.established

    async def establish(self) -> None:
        """Run the handshake to completion. Initiator sends first; responder
        replies. Raises HandshakeError (fail-closed) on any failure."""
        if self._ch.established:
            return
        if self._ch.is_initiator:
            await self._inner.write(self._ch.start())  # framed msg1
        # KK is one inbound message per side; loop until transport keys exist.
        while not self._ch.established:
            try:
                chunk = await self._inner.read()
            except asyncio.TimeoutError:
                # The AOA/USB pipe is silent until the peer writes its handshake
                # message and raises TimeoutError on each idle poll (see
                # aoa.host.read). Treat exactly as the bridge's data loop does —
                # keep waiting — instead of failing the handshake on the first
                # idle gap (which would drop every session whose peer is a beat
                # slow to send msg1).
                continue
            if not chunk:
                continue  # transient empty read; keep waiting
            msg = self._hs_reader.feed(chunk)
            if msg is None:
                continue  # partial handshake message; read more
            reply = self._ch.feed(msg)  # unframed in -> framed reply or None
            if reply is not None:
                await self._inner.write(reply)
        # The peer may coalesce the first transport record into the same read as
        # the final handshake message — hand any leftover bytes to the record
        # reader now, else the record stream desyncs (fail-closed).
        leftover = self._hs_reader.remaining()
        if leftover:
            self._carry = self._reader.feed(leftover)

        # v2 (B5): additive PQ handshake over the now-encrypted transport.
        if self._ch.is_pq:
            await self._pq_handshake()

    async def _read_exact(self, n: int) -> bytes:
        """Read exactly n decrypted bytes (PQ messages are fixed-size). Any
        excess from a record is pushed back onto the carry for the next read."""
        buf = bytearray()
        while len(buf) < n:
            chunk = await self.read()
            if not chunk:
                continue  # transient empty poll
            buf += chunk
            if _PQ_DEBUG:
                _log.warning("PQ-DBG _read_exact +%d = %d/%d", len(chunk), len(buf), n)
        if len(buf) > n:
            self._carry = bytes(buf[n:]) + self._carry
        return bytes(buf[:n])

    async def _pq_handshake(self) -> None:
        """Hybrid ML-KEM-1024 rekey AFTER the authenticated Noise handshake.
        Initiator sends its ephemeral ML-KEM pubkey; responder encapsulates and
        returns the ciphertext; both derive the same secret, rekey the transport
        (bound to the handshake hash), then exchange PQ_CONFIRM under the new keys
        — any failure is fail-closed (DecryptError/HandshakeError propagate)."""
        from . import pq
        from .errors import DecryptError
        ch = self._ch
        if _PQ_DEBUG:
            _log.warning("PQ-DBG role=%s h_noise=%s ksend=%s/n%s krecv=%s/n%s",
                         "init" if ch.is_initiator else "resp",
                         (ch.handshake_hash or b"").hex(),
                         _hp(getattr(ch._cs_send, "_key", None)),
                         getattr(ch._cs_send, "_nonce", "?"),
                         _hp(getattr(ch._cs_recv, "_key", None)),
                         getattr(ch._cs_recv, "_nonce", "?"))
        if self._ch.is_initiator:
            priv = pq.mlkem_generate()
            pub_raw = pq.mlkem_public_bytes(priv)
            await self.write(pub_raw)                             # MLKEM_PUBKEY (1568B)
            ct = await self._read_exact(pq.MLKEM_CT_LEN)          # MLKEM_CT (1568B)
            ss = pq.mlkem_decapsulate(priv, ct)
            if _PQ_DEBUG:
                _log.warning("PQ-DBG init pubkey=%s ct=%s ss=%s", _hp(pub_raw), _hp(ct), _hp(ss))
        else:
            peer_pub = await self._read_exact(pq.MLKEM_PUBKEY_LEN)
            ct, ss = pq.mlkem_encapsulate(peer_pub)
            if _PQ_DEBUG:
                n_before = getattr(ch._cs_send, "_nonce", "?")
                framed = ch.encrypt(ct)                  # u16 len + ciphertext (one record)
                cipher = framed[2:]                      # exactly what the peer decrypts
                _log.warning("PQ-DBG resp CT-SEND framed=%d cipher=%d nonce=%s sha16=%s head=%s tail=%s",
                             len(framed), len(cipher), n_before, _hp(cipher),
                             cipher[:8].hex(), cipher[-8:].hex())
                await self._inner.write(framed)
                _log.warning("PQ-DBG resp pubkey=%s ct=%s ss=%s", _hp(peer_pub), _hp(ct), _hp(ss))
            else:
                await self.write(ct)
        self._ch.pq_rekey(ss)                                     # rekey both directions
        await self.write(pq.PQ_CONFIRM)                           # under k' (new keys)
        peer_confirm = await self._read_exact(len(pq.PQ_CONFIRM))
        if peer_confirm != pq.PQ_CONFIRM:
            raise DecryptError("PQ confirm mismatch — fail closed")

    async def read(self) -> bytes:
        """Return the next decrypted plaintext chunk (b"" on transient empty)."""
        if not self._ch.established:
            raise NotEstablishedError("read before establish()")
        if self._carry:
            out, self._carry = self._carry, b""
            return out
        while True:
            chunk = await self._inner.read()
            if not chunk:
                return b""  # transient; let the caller's loop poll again
            out = self._reader.feed(chunk)  # raises DecryptError -> fail closed
            if out:
                return out
            # complete record not yet buffered; read more

    async def write(self, data: bytes) -> None:
        if not self._ch.established:
            raise NotEstablishedError("write before establish()")
        if data:
            await self._inner.write(self._ch.encrypt(data))

    async def close(self) -> None:
        await self._inner.close()
