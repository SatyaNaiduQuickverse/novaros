"""B5 v2 loopback: hybrid X25519 + ML-KEM-1024 over an in-memory pipe.

Validates the full v2 flow end-to-end WITHOUT BLE/ground:
  Noise_KK (AESGCM/SHA512) handshake -> ML-KEM encaps/decaps exchange ->
  transcript-bound rekey -> PQ_CONFIRM -> encrypted transport both directions.
Run: python3 -m drone_bridge.tests.test_pq_v2
"""
from __future__ import annotations

import asyncio

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives import serialization as _ser

from drone_bridge.nova_sec import NovaSecureChannel, SecureStream, keys
from drone_bridge.nova_sec.errors import HandshakeError, DecryptError


def _gen() -> tuple[bytes, bytes]:
    p = X25519PrivateKey.generate()
    raw = p.private_bytes(_ser.Encoding.Raw, _ser.PrivateFormat.Raw, _ser.NoEncryption())
    return raw, keys.public_from_private(raw)


class _Link:
    """One direction of an in-memory byte pipe."""
    def __init__(self) -> None:
        self.q: asyncio.Queue[bytes] = asyncio.Queue()


class _T:
    def __init__(self, rx: _Link, tx: _Link) -> None:
        self._rx, self._tx = rx, tx
    async def read(self) -> bytes:
        return await self._rx.q.get()
    async def write(self, data: bytes) -> None:
        await self._tx.q.put(bytes(data))
    async def close(self) -> None:
        await self._tx.q.put(b"")


async def main() -> int:
    a_priv, a_pub = _gen()
    b_priv, b_pub = _gen()
    a2b, b2a = _Link(), _Link()

    init = NovaSecureChannel(local_private_raw=a_priv, remote_public_raw=b_pub, initiator=True,  pq=True)
    resp = NovaSecureChannel(local_private_raw=b_priv, remote_public_raw=a_pub, initiator=False, pq=True)
    sI = SecureStream(_T(b2a, a2b), init)   # initiator: rx=b2a, tx=a2b
    sR = SecureStream(_T(a2b, b2a), resp)   # responder: rx=a2b, tx=b2a

    await asyncio.wait_for(asyncio.gather(sI.establish(), sR.establish()), timeout=15)
    assert init.is_pq and resp.is_pq
    assert init.handshake_hash == resp.handshake_hash and len(init.handshake_hash) == 64
    print("  [1] v2 handshake + ML-KEM rekey + PQ_CONFIRM ESTABLISHED ✓ "
          "(suite AESGCM/SHA512, h=%dB)" % len(init.handshake_hash))

    await sI.write(b"hello-pq")
    assert (await sR.read()) == b"hello-pq"
    print("  [2] initiator->responder round-trip ✓")

    big = b"x" * 5000
    await sR.write(big)
    got = b""
    while len(got) < len(big):
        got += await sI.read()
    assert got == big
    print("  [3] responder->initiator 5 KB round-trip ✓ (multi-record)")

    # wrong-key responder -> handshake must fail closed
    c_priv, _ = _gen()
    bad_init = NovaSecureChannel(local_private_raw=a_priv, remote_public_raw=b_pub, initiator=True,  pq=True)
    bad_resp = NovaSecureChannel(local_private_raw=b_priv, remote_public_raw=keys.public_from_private(c_priv), initiator=False, pq=True)
    x2y, y2x = _Link(), _Link()
    bI = SecureStream(_T(y2x, x2y), bad_init)
    bR = SecureStream(_T(x2y, y2x), bad_resp)
    try:
        await asyncio.wait_for(asyncio.gather(bI.establish(), bR.establish()), timeout=10)
        print("  [4] FAIL — wrong-key handshake unexpectedly succeeded"); return 1
    except (HandshakeError, DecryptError, asyncio.TimeoutError):
        print("  [4] wrong-key handshake fails closed ✓")

    print("\nV2 PQ LOOPBACK: ALL PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
