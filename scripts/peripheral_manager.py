#!/usr/bin/env python3
"""
peripheral_manager — reconcile generic passthrough bridges to plugged devices.

A small, conservative reconcile loop (like a tiny k8s controller):
  desired state = one generic peripheral-bridge container per plugged serial
                  device that is classified Tier-2 generic AND passive
  actual state  = the `periph-*` containers currently running
  reconcile     = start the missing ones, stop the extra ones

SAFETY — this is deliberately narrow:
  • It ONLY ever creates/removes containers named `periph-*`. It can never touch
    drone-control, elrs, the modem, the camera, or any core container.
  • It ONLY auto-bridges devices the catalog classifies as driver=generic AND
    safety=passive. Tier-1 devices (FC/ESP/modem/camera) and actuated devices
    are skipped — they are owned by core services / need a safety gate.
  • Default action is PLAN (print what it would do). Use `apply` to act.

Usage:
  peripheral_manager.py plan       # show desired vs running, no changes
  peripheral_manager.py apply      # start/stop to converge (needs docker)
  peripheral_manager.py status     # running bridges + their /healthz
Classification comes from `nova peripheral detect --json` (single source of
truth). For tests, feed devices on stdin with `--stdin`.
"""
import subprocess, json, sys, hashlib, os

IMAGE  = "novaros/peripheral-bridge:latest"
PREFIX = "periph-"
BASE_PORT = 5005
DEFAULT_BAUD = 115200
# Per-device overrides (baud/name), so a GPS@9600 isn't read at 115200.
# Lines: match|baud|name   (match = case-insensitive substring of the by-id name)
CONF = os.environ.get("NOVA_PERIPH_CONF", "/etc/nova/peripherals.conf")
# Call the repo's CLI directly so we don't depend on `nova` being on PATH.
NOVA = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "cli", "nova")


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


def _run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def detect(from_stdin=False):
    if from_stdin:
        data = json.load(sys.stdin)
        return data.get("devices", data if isinstance(data, list) else [])
    out = _run([NOVA, "--json", "peripheral", "detect"])
    try:
        return json.loads(out.stdout).get("devices", [])
    except Exception:
        sys.stderr.write("peripheral_manager: could not read peripheral detect --json\n")
        return []


def _slug(dev):
    return hashlib.sha1(dev.encode()).hexdigest()[:10]


def desired(devices):
    """Map container-name -> {device, port, baud} for devices we should bridge."""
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
    start = [n for n in des if n not in run]
    stop  = [n for n in run if n not in des]
    return des, start, stop


def _image_exists():
    return _run(["docker", "image", "inspect", IMAGE]).returncode == 0


def apply():
    des, start, stop = plan()
    if start and not _image_exists():
        sys.stderr.write(f"peripheral_manager: image {IMAGE} missing — build it:\n"
                         "  docker compose -f modules/peripheral_bridge/docker-compose.yml build\n")
        return des, [], stop
    for n in stop:
        print(f"stop  {n}")
        _run(["docker", "rm", "-f", n])
    for n in start:
        d = des[n]
        print(f"start {n}  ({d['device']} @ {d['baud']} -> :{d['port']})")
        _run(["docker", "run", "-d", "--name", n, "--restart", "unless-stopped",
              "--network", "host",
              "--device", f"{d['device']}:{d['device']}",
              "-e", f"PERIPH_DEVICE={d['device']}",
              "-e", f"PERIPH_PORT={d['port']}",
              "-e", f"PERIPH_BAUD={d['baud']}",
              "-e", f"PERIPH_NAME={n}", IMAGE])
    return des, start, stop


def bridge_one(device, baud=DEFAULT_BAUD, port=BASE_PORT, name=None):
    """One-shot: bring up a single bridge for a specific device (manual case)."""
    if not _image_exists():
        return {"ok": False, "error": f"image {IMAGE} missing — "
                "docker compose -f modules/peripheral_bridge/docker-compose.yml build"}
    cname = name or _slug(device)
    if not cname.startswith(PREFIX):   # always periph-* so status/doctor track it
        cname = PREFIX + cname
    _run(["docker", "rm", "-f", cname])
    r = _run(["docker", "run", "-d", "--name", cname, "--restart", "unless-stopped",
              "--network", "host", "--device", f"{device}:{device}",
              "-e", f"PERIPH_DEVICE={device}", "-e", f"PERIPH_PORT={port}",
              "-e", f"PERIPH_BAUD={baud}", "-e", f"PERIPH_NAME={cname}", IMAGE])
    ok = r.returncode == 0
    return {"ok": ok, "container": cname, "port": port, "baud": baud,
            "error": (r.stderr.strip() if not ok else None)}


def status():
    rows = []
    for n in running():
        port = _run(["docker", "inspect", "-f",
                     '{{range .Config.Env}}{{println .}}{{end}}', n]).stdout
        p = next((l.split("=")[1] for l in port.splitlines() if l.startswith("PERIPH_PORT=")), "?")
        health = _run(["curl", "-s", "-m", "3", f"http://localhost:{p}/healthz"]).stdout
        rows.append((n, p, health.strip() or "(no response)"))
    return rows


def main():
    args = sys.argv[1:]
    cmd = args[0] if args else "plan"
    from_stdin = "--stdin" in args

    if cmd == "plan":
        des, start, stop = plan(detect(from_stdin) if from_stdin else None)
        print(json.dumps({"desired": des, "to_start": start, "to_stop": stop}, indent=2))
    elif cmd == "apply":
        des, start, stop = apply()
        print(json.dumps({"started": start, "stopped": stop,
                          "desired_count": len(des)}, indent=2))
    elif cmd == "status":
        for n, p, h in status():
            print(f"{n}  :{p}\n   {h}")
        if not running():
            print("(no peripheral bridges running)")
    elif cmd == "bridge":
        # peripheral_manager.py bridge <device> [--baud N] [--port P] [--name X]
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
        sys.stderr.write("usage: peripheral_manager.py plan|apply|status|bridge [--stdin]\n")
        sys.exit(2)


if __name__ == "__main__":
    main()
