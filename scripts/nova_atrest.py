#!/usr/bin/env python3
"""nova-atrest — operator CLI for Nova at-rest encryption (SEC-AR2).

Implements the source/release split for sensitive on-device data:

    plaintext MASTER (edited normally, kept OUT of the shipped image)
        │  encrypt
        ▼
    encrypted BLOB  (NOVAENC1...) — this is what ships on field units; the app
                                    decrypts it into RAM at startup.

Master key lives at /etc/drone/atrest/master.key (0600, root). Override with
$NOVA_ATREST_KEY_FILE. Dev loop to change a value:
    nova-atrest decrypt <blob> > x.json && $EDITOR x.json
    nova-atrest encrypt x.json <label> --out <blob> && rm x.json   # then restart

Commands:
    init-key                       create the master key (refuses to clobber)
    encrypt <src> <label> --out B  encrypt plaintext file -> blob
    decrypt <blob> [--name L]      decrypt blob -> stdout
    status [blob ...]              show key + inspect blob headers
"""
from __future__ import annotations

import argparse
import os
import sys

# secure_store is shipped alongside the drone_control package; allow running
# the CLI from the host by pointing at it via $NOVA_SECURE_STORE_DIR or the
# default in-repo location.
for _cand in (
    os.environ.get("NOVA_SECURE_STORE_DIR"),
    os.path.join(os.path.dirname(__file__), "..", "ros2", "src", "drone_control", "drone_control"),
    os.path.dirname(__file__),
):
    if _cand and os.path.isfile(os.path.join(_cand, "secure_store.py")):
        sys.path.insert(0, _cand)
        break
import secure_store as ss  # noqa: E402


def _err(msg: str) -> int:
    print(f"nova-atrest: {msg}", file=sys.stderr)
    return 1


def cmd_init_key(a) -> int:
    try:
        p = ss.generate_master_key(a.key_file)
    except ss.AtRestError as e:
        return _err(str(e))
    print(f"master key created: {p} (0600)")
    print("BACK THIS UP securely + OFF the shipped image. Losing it = unrecoverable blobs.")
    return 0


def cmd_encrypt(a) -> int:
    try:
        master = ss.load_master_key(a.key_file)
        ss.encrypt_file(a.src, a.out, a.label, master=master)
    except (ss.AtRestError, OSError) as e:
        return _err(str(e))
    size = os.path.getsize(a.out)
    print(f"encrypted {a.src} -> {a.out}  (label={a.label!r}, {size} B, NOVAENC1)")
    return 0


def cmd_decrypt(a) -> int:
    try:
        data = ss.load(a.blob, expected_name=a.name, master=ss.load_master_key(a.key_file))
    except (ss.AtRestError, OSError) as e:
        return _err(str(e))
    sys.stdout.buffer.write(data)
    return 0


def cmd_status(a) -> int:
    kf = ss.key_file_path(a.key_file)
    if kf.exists():
        mode = oct(os.stat(kf).st_mode & 0o777)
        print(f"master key: {kf}  present  mode={mode}")
    else:
        print(f"master key: {kf}  MISSING (run: nova-atrest init-key)")
    for b in a.blobs:
        try:
            raw = open(b, "rb").read()
            ok = raw[:8] == ss.MAGIC
            if ok:
                nlen = raw[9]
                label = raw[10:10 + nlen].decode("ascii", "replace")
                print(f"  {b}: NOVAENC1 v{raw[8]} label={label!r} {len(raw)} B")
            else:
                print(f"  {b}: NOT a Nova at-rest blob")
        except OSError as e:
            print(f"  {b}: {e}")
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="nova-atrest", description="Nova at-rest encryption CLI")
    p.add_argument("--key-file", default=None, help="master key path (default $NOVA_ATREST_KEY_FILE or /etc/drone/atrest/master.key)")
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("init-key").set_defaults(fn=cmd_init_key)

    pe = sub.add_parser("encrypt")
    pe.add_argument("src")
    pe.add_argument("label")
    pe.add_argument("--out", required=True)
    pe.set_defaults(fn=cmd_encrypt)

    pd = sub.add_parser("decrypt")
    pd.add_argument("blob")
    pd.add_argument("--name", default=None, help="assert the blob's logical label")
    pd.set_defaults(fn=cmd_decrypt)

    pst = sub.add_parser("status")
    pst.add_argument("blobs", nargs="*")
    pst.set_defaults(fn=cmd_status)

    a = p.parse_args(argv)
    return a.fn(a)


if __name__ == "__main__":
    raise SystemExit(main())
