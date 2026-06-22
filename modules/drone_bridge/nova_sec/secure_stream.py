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
from typing import Protocol

from .channel import HandshakeReader, NovaSecureChannel, RecordReader
from .errors import NotEstablishedError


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
