#!/usr/bin/env python3
"""
gps_nmea — Tier-3 reference driver: a USB GPS (NMEA 0183) → structured telemetry.

The first real driver built from the template, and the worked example for
docs/PERIPHERALS.md. It interprets the raw NMEA stream the generic passthrough
would only hand you as bytes — turning $GPGGA/$GPRMC into lat/lon/alt/sats/fix.

Env: PERIPH_DEVICE (required), PERIPH_BAUD (GPS usually 9600), PERIPH_PORT (5005),
     PERIPH_NAME (label).

HTTP:
  GET /healthz   {ok, name, device, connected, bytes_in, sentences, uptime_s}
  GET /data      latest fix {lat, lon, alt_m, sats, fix, speed_kn, course, time_utc}
"""
import os, sys, time, threading

PERIPH_DEVICE = os.environ.get("PERIPH_DEVICE", "")
PERIPH_BAUD   = int(os.environ.get("PERIPH_BAUD", "9600"))
PERIPH_PORT   = int(os.environ.get("PERIPH_PORT", "5005"))
PERIPH_NAME   = os.environ.get("PERIPH_NAME", "gps")

# accumulated fix (different sentences fill different fields)
_fix = {"lat": None, "lon": None, "alt_m": None, "sats": None,
        "fix": 0, "speed_kn": None, "course": None, "time_utc": None}


def _dm_to_deg(dm, hemi):
    """NMEA ddmm.mmmm + hemisphere → signed decimal degrees."""
    if not dm:
        return None
    dot = dm.find(".")
    deg_len = dot - 2 if dot >= 2 else 0
    deg = float(dm[:deg_len] or 0)
    minutes = float(dm[deg_len:] or 0)
    val = deg + minutes / 60.0
    return -val if hemi in ("S", "W") else val


def parse(line):
    """Update the accumulated fix from one NMEA sentence; return it (or None)."""
    if not line.startswith("$") or "," not in line:
        return None
    f = line.split("*")[0].split(",")
    typ = f[0][-3:]   # GGA / RMC / VTG ... (ignore talker id)
    try:
        if typ == "GGA" and len(f) >= 10:
            _fix["time_utc"] = f[1] or _fix["time_utc"]
            _fix["lat"] = _dm_to_deg(f[2], f[3])
            _fix["lon"] = _dm_to_deg(f[4], f[5])
            _fix["fix"] = int(f[6] or 0)
            _fix["sats"] = int(f[7] or 0)
            _fix["alt_m"] = float(f[9]) if f[9] else None
        elif typ == "RMC" and len(f) >= 9:
            _fix["time_utc"] = f[1] or _fix["time_utc"]
            if f[2] == "A":  # A=valid
                _fix["lat"] = _dm_to_deg(f[3], f[4])
                _fix["lon"] = _dm_to_deg(f[5], f[6])
            _fix["speed_kn"] = float(f[7]) if f[7] else None
            _fix["course"] = float(f[8]) if f[8] else None
        else:
            return None
    except (ValueError, IndexError):
        return None
    return dict(_fix)


class Driver:
    def __init__(self, device, baud):
        self.device, self.baud = device, baud
        self.connected = False
        self.bytes_in = 0
        self.sentences = 0
        self.latest = None
        self.t0 = None
        self._buf = bytearray()
        self._lock = threading.Lock()

    def _feed(self, data):
        with self._lock:
            self.bytes_in += len(data)
        for b in data:
            if b in (0x0a, 0x0d):
                if self._buf:
                    self._handle(bytes(self._buf).decode("ascii", "replace"))
                    self._buf.clear()
            else:
                self._buf.append(b)

    def _handle(self, line):
        rec = parse(line)
        if rec is not None:
            with self._lock:
                self.latest = rec
                self.sentences += 1

    def snapshot(self):
        with self._lock:
            up = (time.monotonic() - self.t0) if self.t0 else 0.0
            return {"name": PERIPH_NAME, "device": self.device, "connected": self.connected,
                    "bytes_in": self.bytes_in, "sentences": self.sentences,
                    "uptime_s": round(up, 1), "latest": self.latest}

    def start(self):
        self.t0 = time.monotonic()
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        import serial
        while True:
            try:
                ser = serial.Serial(self.device, self.baud, timeout=0.2)
                self.connected = True
                sys.stderr.write(f"[{PERIPH_NAME}] open {self.device} @ {self.baud}\n")
                while True:
                    d = ser.read(256)
                    if d:
                        self._feed(d)
            except Exception as e:
                self.connected = False
                sys.stderr.write(f"[{PERIPH_NAME}] {self.device}: {e}; retry 2s\n")
                time.sleep(2)


def main():
    if not PERIPH_DEVICE:
        sys.stderr.write("PERIPH_DEVICE not set\n"); sys.exit(2)
    drv = Driver(PERIPH_DEVICE, PERIPH_BAUD); drv.start()
    from flask import Flask, jsonify
    app = Flask(__name__)

    @app.get("/healthz")
    def healthz():
        s = drv.snapshot(); s["ok"] = s["connected"]
        return jsonify({k: s[k] for k in s if k != "latest"}), (200 if s["connected"] else 503)

    @app.get("/data")
    def data():
        return jsonify(drv.snapshot()["latest"] or {})

    app.run(host="0.0.0.0", port=PERIPH_PORT, threaded=True)


if __name__ == "__main__":
    main()
