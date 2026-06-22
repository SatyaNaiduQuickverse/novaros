"""In-memory loopback for the drone BLE NSC responder (Phase 2B-#2).

Drives a REAL Noise_KK handshake between a stand-in initiator (groundpi) and
our SecureBleSession responder over a 23-byte-MTU in-memory transport (20-byte
fragments), then exercises a small + a 5 KB request/response round-trip and a
tamper case that must fail-closed. No BLE, no dbus, no flight code.

Run:  PYTHONPATH=<repo>/modules <venv>/bin/python -m drone_bridge.tests.test_secure_rpc
"""
from __future__ import annotations

import asyncio
import struct

from drone_bridge import rpc, secure_rpc
from drone_bridge.nova_sec import NovaSecureChannel, SecureStream, keys

FRAG = 20  # att_mtu(23) - 3


class QTransport:
    """In-memory async byte transport (the stand-in initiator's side)."""
    def __init__(self, inq, outq, frag): self._in, self._out, self._f = inq, outq, frag
    async def read(self): return await self._in.get()
    async def write(self, data):
        for i in range(0, len(data), self._f):
            await self._out.put(data[i : i + self._f])
    async def close(self): await self._out.put(b"")


async def echo_dispatch(req: rpc.RpcRequest) -> rpc.RpcResponse:
    return rpc.RpcResponse(req_id=req.req_id, status=200,
                           body=b"echo:" + req.path.encode() + b":" + req.body)


async def main() -> int:
    # fresh identities (mechanics test; real keys exercised cross-box)
    gp_priv = keys.generate_private_raw(); gp_pub = keys.public_from_private(gp_priv)
    dr_priv = keys.generate_private_raw(); dr_pub = keys.public_from_private(dr_priv)

    c2d: asyncio.Queue = asyncio.Queue()   # central → drone
    d2c: asyncio.Queue = asyncio.Queue()   # drone → central

    # --- responder (drone) ---
    session = secure_rpc.SecureBleSession(
        drone_private_raw=dr_priv, groundpi_public_raw=gp_pub,
        send_fragment=lambda chunk: d2c.put(chunk),
        dispatch=echo_dispatch, frag_size=FRAG, handshake_timeout_s=5.0,
    )
    async def drone_rx_pump():
        while True:
            chunk = await c2d.get()
            if chunk == b"":
                break
            session.feed(chunk)
    pump = asyncio.create_task(drone_rx_pump())
    run  = asyncio.create_task(session.run())

    # --- initiator (groundpi stand-in) ---
    init = SecureStream(QTransport(d2c, c2d, FRAG),
                        NovaSecureChannel(local_private_raw=gp_priv,
                                          remote_public_raw=dr_pub, initiator=True))
    await asyncio.wait_for(init.establish(), 5.0)
    assert init.established and session.alive, "handshake failed"
    print("  [1] handshake ESTABLISHED (Noise_KK over 20-byte frags) ✓")

    async def round_trip(path, body):
        req = rpc.RpcRequest(req_id=7, flags=rpc.FLAG_EOM,
                             method=rpc.METHOD_GET, path=path, body=body)
        await init.write(req.encode())
        data = b""
        rsp = None
        while rsp is None:
            data += await asyncio.wait_for(init.read(), 5.0)
            rsp = rpc.ResponseReassembler().feed(data) if len(data) >= rpc.RSP_HDR_SIZE else None
        return rsp

    # small body
    r = await round_trip("/telemetry/state", b"")
    assert r.status == 200 and r.body == b"echo:/telemetry/state:", r
    print("  [2] small request round-trip ✓ (status=200, body matches)")

    # 5 KB body (spans many records/fragments)
    big = b"x" * 5000
    r = await round_trip("/mission", big)
    assert r.status == 200 and r.body == b"echo:/mission:" + big, "5KB body mismatch"
    print("  [3] 5 KB request round-trip ✓ (fragmentation + reassembly)")

    # tamper / forged record → must fail-closed
    session.feed(struct.pack(">H", 48) + b"\x00" * 48)   # valid framing, bad AEAD
    await asyncio.sleep(0.3)
    assert not session.alive, "tamper did NOT fail-closed!"
    print("  [4] forged record → session fail-closed ✓")

    await session.close()
    pump.cancel(); run.cancel()
    print("\nLOOPBACK: ALL PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
