"""Nova Secure Channel — provisioning CLI.

Bench enrollment, run once per device during manufacture:

  # generate this endpoint's identity (private key sealed 0600)
  python -m nova_sec.provision keygen --out /etc/groundpi/nsc/groundpi.key
  # -> prints this endpoint's PUBLIC key (share with the peer to pin)

  # show the public key for an existing private key
  python -m nova_sec.provision pubkey --key /etc/groundpi/nsc/groundpi.key

  # pin a peer's public key into this endpoint's registry
  python -m nova_sec.provision pin --registry /etc/groundpi/nsc/peers \
      --name novalinux --pub <base64-pubkey>

The trust model: each side's PRIVATE key never leaves its device; the
PUBLIC keys are exchanged out-of-band on the bench and pinned. Only pinned
peers can complete a handshake.
"""

from __future__ import annotations

import argparse
import sys

from . import keys


def _keygen(args: argparse.Namespace) -> int:
    priv = keys.generate_private_raw()
    keys.save_private(priv, args.out, mode=args.mode)
    pub = keys.public_from_private(priv)
    print(f"wrote private key (mode {oct(args.mode)}): {args.out}", file=sys.stderr)
    print(keys.b64(pub))  # stdout = the public key to share + pin
    return 0


def _pubkey(args: argparse.Namespace) -> int:
    priv = keys.load_private(args.key)
    print(keys.b64(keys.public_from_private(priv)))
    return 0


def _pin(args: argparse.Namespace) -> int:
    from pathlib import Path

    reg = keys.PeerRegistry.load(args.registry) if Path(args.registry).exists() else keys.PeerRegistry()
    reg.add(args.name, keys.unb64(args.pub))
    reg.save(args.registry)
    print(f"pinned peer '{args.name}' in {args.registry}", file=sys.stderr)
    return 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="nova_sec.provision", description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)

    g = sub.add_parser("keygen", help="generate a new identity keypair")
    g.add_argument("--out", required=True, help="path to write the private key")
    g.add_argument("--mode", type=lambda s: int(s, 8), default=0o600, help="octal file mode (default 0600)")
    g.set_defaults(func=_keygen)

    k = sub.add_parser("pubkey", help="print the public key for a private key")
    k.add_argument("--key", required=True)
    k.set_defaults(func=_pubkey)

    pn = sub.add_parser("pin", help="pin a peer public key in a registry")
    pn.add_argument("--registry", required=True)
    pn.add_argument("--name", required=True)
    pn.add_argument("--pub", required=True, help="peer public key (base64)")
    pn.set_defaults(func=_pin)

    args = p.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
