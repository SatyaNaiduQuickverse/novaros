#!/usr/bin/env python3
"""
peripheral_manager — classify plugged devices + reconcile generic bridges.

Owns the peripheral logic and data:
  • reads the neutral catalog (cli/lib/peripherals.json) directly,
  • scans /dev for plugged devices and classifies them,
  • reconciles generic passthrough bridges (desired vs running),
  • brings up a single bridge on demand.

The nova CLI (bash) is a thin front-end that calls THIS for data/actions — one
direction (bash → python), no cross-language round-trips.

SAFETY: only ever creates/removes `periph-*` containers; only auto-bridges
devices classified driver=generic AND safety=passive; never touches core
containers, actuators, or Tier-1 devices.

Usage:
  peripheral_manager.py catalog            print the catalog (json)
  peripheral_manager.py detect             classify plugged devices (json)
  peripheral_manager.py plan               desired vs running (json, no changes)
  peripheral_manager.py apply              start/stop bridges to converge
  peripheral_manager.py status             running bridges + health
  peripheral_manager.py bridge <dev> [--baud N] [--port P] [--name X]
  (detect/plan accept --stdin to read a devices json for testing)
"""
import subprocess, json, sys, hashlib, os

IMAGE  = "novaros/peripheral-bridge:latest"
PREFIX = "periph-"
BASE_PORT = 5005
DEFAULT_BAUD = 115200
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CATALOG_PATH = os.path.join(REPO, "cli", "lib", "peripherals.json")
# Per-device baud/name overrides: lines  match|baud|name
CONF = os.environ.get("NOVA_PERIPH_CONF", "/etc/nova/peripherals.conf")
SERIAL_DIR = "/dev/serial/by-id"
VIDEO_DIR  = "/dev/v4l/by-id"


def _run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


# ── catalog + classification (single source of truth) ───────────────────────
def load_catalog():
    try:
        return json.load(open(CATALOG_PATH)).get("catalog", [])
    except Exception as e:
        sys.stderr.write(f"peripheral_manager: cannot read {CATALOG_PATH}: {e}\n")
        return []


def classify_one(byid, bus, path, catalog):
    for row in catalog:
        if row.get("bus") != bus:
            continue
        for m in row.get("match", []):
            if m == "*" or m.lower() in byid.lower():
                return {"device": path, "byid": byid, "bus": bus, "type": row["key"],
                        "protocol": row["protocol"], "driver": row["driver"],
                        "tier": row["tier"], "safety": row["safety"]}
    return {"device": path, "byid": byid, "bus": bus, "type": "unknown",
            "protocol": "?", "driver": "generic", "tier": 2, "safety": "passive"}


def scan_devices():
    cat = load_catalog()
    out = []
    try:
        for n in sorted(os.listdir(SERIAL_DIR)):
            out.append(classify_one(n, "usb-serial", os.path.join(SERIAL_DIR, n), cat))
    except FileNotFoundError:
        pass
    try:
        for n in sorted(os.listdir(VIDEO_DIR)):
            if "index0" in n:
                out.append(classify_one(n, "usb-video", os.path.join(VIDEO_DIR, n), cat))
    except FileNotFoundError:
        pass
    return out


def detect(from_stdin=False):
    if from_stdin:
        data = json.load(sys.stdin)
        return data.get("devices", data if isinstance(data, list) else [])
    return scan_devices()


# ── per-device overrides ────────────────────────────────────────────────────
def read_conf():
    rows = []
    try:
        for ln in open(CONF):
            ln = ln.split("#", 1)[0].strip()
            if not ln:
                continue
            parts = (ln.split("|") + ["", "", ""])[:3]
            rows.append({"match": parts[0].strip(),
                         "baud": int(parts[1]) if parts[1].strip().isdigit() else DEFAULT_BAUD,
                         "name": parts[2].strip()})
    except FileNotFoundError:
        pass
    return rows


def _override(device, conf):
    for r in conf:
        if r["match"] and r["match"].lower() in device.lower():
            return r["baud"], (r["name"] or None)
    return DEFAULT_BAUD, None


# ── reconcile ───────────────────────────────────────────────────────────────
def _slug(device):
    return hashlib.sha1(device.encode()).hexdigest()[:10]


def desired(devices):
    """container-name -> {device(full path), port, baud} for devices to bridge."""
    conf = read_conf()
    gens = [d for d in devices
            if d.get("driver") == "generic"
            and d.get("safety") == "passive"
            and d.get("bus") == "usb-serial"]
    out = {}
    for i, d in enumerate(sorted(gens, key=lambda z: z["device"])):
        baud, _name = _override(d["device"], conf)
        out[PREFIX + _slug(d["device"])] = {"device": d["device"], "port": BASE_PORT + i, "baud": baud}
    return out


def running():
    out = _run(["docker", "ps", "-a", "--format", "{{.Names}}"])
    return [n for n in out.stdout.split() if n.startswith(PREFIX)]


def plan(devices=None):
    des = desired(devices if devices is not None else detect())
    run = set(running())
    return des, [n for n in des if n not in run], [n for n in run if n not in des]


def _image_exists():
    return _run(["docker", "image", "inspect", IMAGE]).returncode == 0


def _docker_run(name, device, port, baud):
    return _run(["docker", "run", "-d", "--name", name, "--restart", "unless-stopped",
                 "--network", "host", "--device", f"{device}:{device}",
                 "-e", f"PERIPH_DEVICE={device}", "-e", f"PERIPH_PORT={port}",
                 "-e", f"PERIPH_BAUD={baud}", "-e", f"PERIPH_NAME={name}", IMAGE])


def apply():
    des, start, stop = plan()
    if start and not _image_exists():
        sys.stderr.write(f"peripheral_manager: image {IMAGE} missing — build it:\n"
                         "  make build   (or scripts/install_peripheral_manager.sh)\n")
        return des, [], stop
    for n in stop:
        print(f"stop  {n}")
        _run(["docker", "rm", "-f", n])
    for n in start:
        d = des[n]
        print(f"start {n}  ({d['device']} @ {d['baud']} -> :{d['port']})")
        _docker_run(n, d["device"], d["port"], d["baud"])
    return des, start, stop


def bridge_one(device, baud=DEFAULT_BAUD, port=BASE_PORT, name=None):
    if not _image_exists():
        return {"ok": False, "error": f"image {IMAGE} missing — run 'make build'"}
    cname = name or _slug(device)
    if not cname.startswith(PREFIX):   # always periph-* so status/doctor track it
        cname = PREFIX + cname
    _run(["docker", "rm", "-f", cname])
    r = _docker_run(cname, device, port, baud)
    ok = r.returncode == 0
    return {"ok": ok, "container": cname, "port": port, "baud": baud,
            "error": (r.stderr.strip() if not ok else None)}


def status():
    rows = []
    for n in running():
        env = _run(["docker", "inspect", "-f",
                    '{{range .Config.Env}}{{println .}}{{end}}', n]).stdout
        p = next((l.split("=")[1] for l in env.splitlines() if l.startswith("PERIPH_PORT=")), "?")
        health = _run(["curl", "-s", "-m", "3", f"http://localhost:{p}/healthz"]).stdout
        rows.append((n, p, health.strip() or "(no response)"))
    return rows


def main():
    args = sys.argv[1:]
    cmd = args[0] if args else "detect"
    from_stdin = "--stdin" in args

    if cmd == "catalog":
        print(json.dumps({"catalog": load_catalog()}, indent=2))
    elif cmd == "detect":
        print(json.dumps({"devices": detect(from_stdin)}, indent=2))
    elif cmd == "plan":
        des, start, stop = plan(detect(from_stdin) if from_stdin else None)
        print(json.dumps({"desired": des, "to_start": start, "to_stop": stop}, indent=2))
    elif cmd == "apply":
        des, start, stop = apply()
        print(json.dumps({"started": start, "stopped": stop, "desired_count": len(des)}, indent=2))
    elif cmd == "status":
        for n, p, h in status():
            print(f"{n}  :{p}\n   {h}")
        if not running():
            print("(no peripheral bridges running)")
    elif cmd == "bridge":
        dev = next((a for a in args[1:] if not a.startswith("--")), None)
        if not dev:
            sys.stderr.write("usage: peripheral_manager.py bridge <device> [--baud N] [--port P] [--name X]\n")
            sys.exit(2)
        def opt(flag, default=None):
            return args[args.index(flag) + 1] if flag in args else default
        res = bridge_one(dev, baud=int(opt("--baud", DEFAULT_BAUD)),
                         port=int(opt("--port", BASE_PORT)), name=opt("--name"))
        print(json.dumps(res, indent=2))
        sys.exit(0 if res["ok"] else 1)
    else:
        sys.stderr.write("usage: peripheral_manager.py catalog|detect|plan|apply|status|bridge [--stdin]\n")
        sys.exit(2)


if __name__ == "__main__":
    main()
