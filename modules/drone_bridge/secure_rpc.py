"""Drone-side BLE RPC over Nova Secure Channel (Phase 2B-#2, RESPONDER).

Mirrors the groundpi `bleaklink/secure_rpc.py`. NSC turns the datagram BLE link
(1 notification == 1 ciphertext fragment) into a PURE byte stream, so the
existing RPC codec rides on top UNCHANGED:

    RpcRequest/RpcResponse (WHOLE packet, eom=1 — no RPC fragmentation)   ← top
       │  rpc.RpcRequest.decode / RpcResponse.encode_single  (10-byte header)
    SecureStream  (Noise_KK; encrypt → u16-length records)
       │
    GattByteStream  (fragment ciphertext to frag_size; WriteValue in / notify out) ← bottom

Layering is byte-exact with the groundpi (verified cross-box over TCP first).
Everything here is GATED + FAIL-CLOSED: any handshake/decrypt/framing failure
ends the session; the caller drops the BLE link and the translator keeper
(independent of BLE) holds the failsafe.
"""
from __future__ import annotations

import asyncio
import logging
import os
import struct
from typing import Awaitable, Callable, Iterator, List

from . import rpc
from .nova_sec import NovaSecureChannel, SecureStream
from .nova_sec.errors import NovaSecError

log = logging.getLogger("drone_bridge.secure_rpc")
_PQ_DBG = os.environ.get("NOVA_PQ_DEBUG", "") not in ("", "0", "false", "False")

# DoS guards: bound how much an unauthenticated/peri-handshake central can make
# us buffer. Normal traffic is a few hundred bytes per request; these ceilings
# are far above that and end the session fail-closed if exceeded.
MAX_INBOUND_FRAGMENTS = 2048          # queued ciphertext fragments (~500 KB)
MAX_REFRAME_BYTES     = 256 * 1024    # decrypted whole-request reassembly

SendFragment = Callable[[bytes], Awaitable[None]]   # push ONE notification chunk
Dispatch     = Callable[[rpc.RpcRequest], Awaitable[rpc.RpcResponse]]


class GattByteStream:
    """The GATT request/response chars as an NSC async byte transport.

    inbound  : feed(raw) from the CHAR_REQUEST WriteValue callback → queue;
               read() drains it. b"" is the close/EOF sentinel only.
    outbound : write(data) fragments to `frag_size` chunks → one notification
               (send_fragment) per chunk.
    """

    def __init__(self, send_fragment: SendFragment, frag_size: int) -> None:
        self._q: asyncio.Queue[bytes] = asyncio.Queue(maxsize=MAX_INBOUND_FRAGMENTS)
        self._send = send_fragment
        self._frag = max(1, frag_size)

    def feed(self, raw: bytes) -> None:
        if _PQ_DBG:
            log.warning("PQ-DBG GBS.feed +%dB qsize=%d head=%s",
                        len(raw), self._q.qsize(), bytes(raw[:4]).hex())
        try:
            self._q.put_nowait(bytes(raw))
        except asyncio.QueueFull:
            # A peer streaming faster than we drain (or never completing the
            # handshake) can't grow memory without bound — drop the backlog and
            # signal EOF so the session ends fail-closed (DoS guard).
            log.warning("NSC inbound queue full (%d frags) — ending session",
                        MAX_INBOUND_FRAGMENTS)
            try:
                while True:
                    self._q.get_nowait()
            except asyncio.QueueEmpty:
                pass
            self._q.put_nowait(b"")

    async def read(self) -> bytes:
        return await self._q.get()          # b"" == closed (set by close())

    async def write(self, data: bytes) -> None:
        for i in range(0, len(data), self._frag):
            await self._send(data[i : i + self._frag])

    async def close(self) -> None:
        self._q.put_nowait(b"")             # unblock a pending read with EOF


class RequestReframer:
    """Re-frame WHOLE RpcRequests out of the decrypted byte stream.

    In secure mode the central sends each request whole (eom=1, no RPC-level
    fragmentation); NSC + GattByteStream handle MTU fragmentation below. So we
    just split complete packets by header length: 10 + path_len + body_len.
    """

    def __init__(self) -> None:
        self._buf = bytearray()

    def feed(self, data: bytes) -> Iterator[rpc.RpcRequest]:
        self._buf += data
        if len(self._buf) > MAX_REFRAME_BYTES:
            raise NovaSecError(
                f"reframe buffer {len(self._buf)} > {MAX_REFRAME_BYTES} (DoS guard)")
        out: List[rpc.RpcRequest] = []
        while len(self._buf) >= rpc.REQ_HDR_SIZE:
            _req_id, _flags, _method, path_len, body_len = struct.unpack_from(
                rpc.REQ_HDR, self._buf, 0,
            )
            pkt = rpc.REQ_HDR_SIZE + path_len + body_len
            if pkt > MAX_REFRAME_BYTES:
                raise NovaSecError(
                    f"oversized RPC frame {pkt} > {MAX_REFRAME_BYTES} (DoS guard)")
            if len(self._buf) < pkt:
                break                       # whole packet not buffered yet
            packet = bytes(self._buf[:pkt])
            del self._buf[:pkt]
            out.append(rpc.RpcRequest.decode(packet))
        return out


class SecureBleSession:
    """One central connection's secure session (drone = Noise_KK RESPONDER).

    Build per central connection, start run() as a task, and feed() it the raw
    CHAR_REQUEST writes. It runs the handshake, then for each decrypted whole
    request calls `dispatch` (the existing HTTP-forward) and writes the whole
    response back encrypted. Fail-closed on any error.
    """

    def __init__(
        self,
        *,
        drone_private_raw: bytes,
        groundpi_public_raw: bytes,
        send_fragment: SendFragment,
        dispatch: Dispatch,
        frag_size: int,
        handshake_timeout_s: float = 10.0,
        pq: bool = False,
    ) -> None:
        self._adapter = GattByteStream(send_fragment, frag_size)
        self._channel = NovaSecureChannel(
            local_private_raw=drone_private_raw,
            remote_public_raw=groundpi_public_raw,
            initiator=False,                 # groundpi central opens link = initiator
            pq=pq,                           # v2: hybrid X25519 + ML-KEM-1024 (B5)
        )
        self._secure = SecureStream(self._adapter, self._channel)
        self._reframer = RequestReframer()
        self._dispatch = dispatch
        self._hs_timeout = handshake_timeout_s
        self._alive = True

    @property
    def alive(self) -> bool:
        return self._alive

    def feed(self, raw: bytes) -> None:
        """Inbound CHAR_REQUEST bytes from the BLE central (ciphertext)."""
        self._adapter.feed(raw)

    async def run(self) -> None:
        try:
            await asyncio.wait_for(self._secure.establish(), self._hs_timeout)
            log.info("BLE NSC handshake ESTABLISHED — Noise_KK mutual auth OK")
            while self._alive:
                data = await self._secure.read()
                if data == b"":
                    break                    # transport closed / EOF
                for req in self._reframer.feed(data):
                    log.info("nsc-rpc %5d %-6s %s (%d B body)",
                             req.req_id, req.method_name, req.path, len(req.body))
                    rsp = await self._dispatch(req)
                    await self._secure.write(rsp.encode_single())  # whole, eom=1
        except asyncio.TimeoutError:
            log.warning("BLE NSC handshake timeout — fail-closed (link dropped)")
        except NovaSecError as e:
            # auth/decrypt/framing failure on an UNTRUSTED central → never
            # surface bytes to the control plane. Drop everything.
            log.warning("BLE NSC fail-closed: %s: %s", type(e).__name__, e)
        except asyncio.CancelledError:
            raise
        except Exception:
            log.exception("BLE NSC session error — fail-closed")
        finally:
            self._alive = False
            try:
                await self._secure.close()
            except Exception:
                pass

    async def close(self) -> None:
        self._alive = False
        await self._adapter.close()
