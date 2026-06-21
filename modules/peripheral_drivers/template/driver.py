#!/usr/bin/env python3
"""
NovaROS peripheral driver TEMPLATE (Tier 3).

Copy this folder to modules/peripheral_drivers/<your-device>/ and fill in the
two TODOs: parse() and (optionally) build_command(). Everything else — serial
I/O, reconnect, health, the HTTP surface — is done for you and matches the
generic bridge, so a driver is "interpret the bytes," not "build from scratch."

When to write one of these (vs. just using the generic passthrough):
  - the raw stream needs INTERPRETING into structured fields, or
  - the device needs framed/checksummed COMMANDS, or
  - you want it to appear as proper telemetry / a typed control surface.
Otherwise use modules/peripheral_bridge (Tier 2) — no code.

Env: PERIPH_DEVICE (required), PERIPH_BAUD (9600/115200/...), PERIPH_PORT (5005),
     PERIPH_NAME (label).

HTTP:
  GET  /healthz   {ok, name, device, connected, bytes_in, parsed_count, uptime_s}
  GET  /data      latest parsed reading (your dict from parse())
  POST /command   body -> build_command() -> bytes written to the device
"""
import os, sys, time, threading, collections

PERIPH_DEVICE = os.environ.get("PERIPH_DEVICE", "")
PERIPH_BAUD   = int(os.environ.get("PERIPH_BAUD", "115200"))
PERIPH_PORT   = int(os.environ.get("PERIPH_PORT", "5005"))
PERIPH_NAME   = os.environ.get("PERIPH_NAME", "template")


# ─────────────────────────── FILL THIS IN ──────────────────────────────────
def parse(line: str):
    """Turn one line of device output into a dict, or return None to ignore it.

    TODO: replace with your device's parsing. Example for a fake "T=23.5,H=40":
        if line.startswith("T="):
            t, h = line.split(",")
            return {"temp_c": float(t[2:]), "humidity": float(h[2:])}
        return None
    """
    line = line.strip()
    return {"raw": line} if line else None


def build_command(body: bytes):
    """Turn an HTTP /command body into the bytes to send to the device.

    TODO: add framing/checksums if the device needs them. Default = passthrough.
    Return None to reject. For ACTUATORS, do not expose this without the
    payload safety gate (see docs/PERIPHERALS.md, PERIPH-5.1).
    """
    return body
# ────────────────────────────────────────────────────────────────────────────


class Driver:
    def __init__(self, device, baud):
        self.device, self.baud = device, baud
        self.connected = False
        self.bytes_in = 0
        self.parsed_count = 0
        self.latest = None
        self.t0 = None
        self._ser = None
        self._buf = bytearray()
        self._lock = threading.Lock()

    def _feed(self, data: bytes):
        with self._lock:
            self.bytes_in += len(data)
        for b in data:
            if b in (0x0a, 0x0d):
                if self._buf:
                    self._handle(bytes(self._buf).decode("utf-8", "replace"))
                    self._buf.clear()
            else:
                self._buf.append(b)

    def _handle(self, line):
        rec = parse(line)
        if rec is not None:
            with self._lock:
                self.latest = rec
                self.parsed_count += 1

    def write(self, body: bytes):
        data = build_command(body)
        if data is None or not (self._ser and self.connected):
            return 0
        return self._ser.write(data) or len(data)

    def snapshot(self):
        with self._lock:
            up = (time.monotonic() - self.t0) if self.t0 else 0.0
            return {"name": PERIPH_NAME, "device": self.device, "connected": self.connected,
                    "bytes_in": self.bytes_in, "parsed_count": self.parsed_count,
                    "uptime_s": round(up, 1), "latest": self.latest}

    def start(self):
        self.t0 = time.monotonic()
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        import serial
        while True:
            try:
                self._ser = serial.Serial(self.device, self.baud, timeout=0.2)
                self.connected = True
                while True:
                    data = self._ser.read(256)
                    if data:
                        self._feed(data)
            except Exception as e:
                self.connected = False
                sys.stderr.write(f"[{PERIPH_NAME}] {self.device}: {e}; retry 2s\n")
                time.sleep(2)


def main():
    if not PERIPH_DEVICE:
        sys.stderr.write("PERIPH_DEVICE not set\n"); sys.exit(2)
    drv = Driver(PERIPH_DEVICE, PERIPH_BAUD); drv.start()
    from flask import Flask, request, jsonify
    app = Flask(__name__)

    @app.get("/healthz")
    def healthz():
        s = drv.snapshot(); s["ok"] = s["connected"]
        return jsonify({k: s[k] for k in s if k != "latest"}), (200 if s["connected"] else 503)

    @app.get("/data")
    def data():
        return jsonify(drv.snapshot()["latest"] or {})

    @app.post("/command")
    def command():
        n = drv.write(request.get_data() or b"")
        return jsonify({"ok": n > 0, "written": n})

    app.run(host="0.0.0.0", port=PERIPH_PORT, threaded=True)


if __name__ == "__main__":
    main()
