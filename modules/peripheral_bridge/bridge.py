#!/usr/bin/env python3
"""
peripheral_bridge — the generic serial/USB passthrough driver.

The Tier-2 catch-all: point it at ANY serial device and it streams the device's
raw bytes out + lets you write bytes in — with zero knowledge of the device's
protocol. A brand-new sensor/radio/gimbal therefore *connects and streams*
immediately; interpreting the bytes into nice telemetry is optional later work.

Env:
  PERIPH_DEVICE   serial device path (e.g. /dev/serial/by-id/usb-...-if00)  [required]
  PERIPH_BAUD     baud rate (default 115200)
  PERIPH_PORT     HTTP port (default 5005)
  PERIPH_NAME     friendly label for /healthz (default "generic")

HTTP (all read-only except /write):
  GET  /healthz         {ok, name, device, connected, baud, bytes_in, bytes_out, uptime_s}
  GET  /raw?n=256       last N bytes as hex (default 256, max 4096)
  GET  /lines?n=20      last N newline-delimited text lines (best-effort utf-8)
  GET  /stream          chunked live hex stream (one line per read)
  POST /write           body = bytes to send; ?hex=1 to send hex-encoded input

Design: a self-contained SerialReader (thread + reconnect + ring buffers) that is
unit-testable against a PTY, wrapped by a tiny Flask app. No NovaROS deps.
"""
import os, sys, time, threading, collections, binascii

PERIPH_DEVICE = os.environ.get("PERIPH_DEVICE", "")
PERIPH_BAUD   = int(os.environ.get("PERIPH_BAUD", "115200"))
PERIPH_PORT   = int(os.environ.get("PERIPH_PORT", "5005"))
PERIPH_NAME   = os.environ.get("PERIPH_NAME", "generic")


class SerialReader:
    """Owns the serial port: a read thread, reconnect, and thread-safe buffers.
    Kept free of Flask so it can be tested directly against a pty."""

    def __init__(self, device, baud, ring_bytes=4096, line_history=200):
        self.device = device
        self.baud = baud
        self._ring = collections.deque(maxlen=ring_bytes)   # recent raw bytes
        self._lines = collections.deque(maxlen=line_history) # recent text lines
        self._linebuf = bytearray()
        self._lock = threading.Lock()
        self._ser = None
        self.connected = False
        self.bytes_in = 0
        self.bytes_out = 0
        self.t0 = None                # set on first start() (avoid import-time clock)
        self._stop = threading.Event()

    # -- ingest is separate from I/O so tests can feed bytes directly ----------
    def _ingest(self, data: bytes):
        if not data:
            return
        with self._lock:
            self._ring.extend(data)
            self.bytes_in += len(data)
            for b in data:
                if b in (0x0a, 0x0d):
                    if self._linebuf:
                        self._lines.append(bytes(self._linebuf).decode("utf-8", "replace"))
                        self._linebuf.clear()
                else:
                    self._linebuf.append(b)

    def recent_raw(self, n):
        with self._lock:
            buf = bytes(self._ring)
        return buf[-n:]

    def recent_lines(self, n):
        with self._lock:
            return list(self._lines)[-n:]

    def write(self, data: bytes):
        ser = self._ser
        if not (ser and self.connected):
            return 0
        n = ser.write(data)
        with self._lock:
            self.bytes_out += (n or len(data))
        return n or len(data)

    def stats(self):
        with self._lock:
            up = (time.monotonic() - self.t0) if self.t0 else 0.0
            return {"name": PERIPH_NAME, "device": self.device, "baud": self.baud,
                    "connected": self.connected, "bytes_in": self.bytes_in,
                    "bytes_out": self.bytes_out, "uptime_s": round(up, 1)}

    def start(self):
        self.t0 = time.monotonic()
        threading.Thread(target=self._run, daemon=True).start()

    def stop(self):
        self._stop.set()

    def _run(self):
        import serial  # pyserial; imported here so tests of _ingest need no dep
        while not self._stop.is_set():
            try:
                self._ser = serial.Serial(self.device, self.baud, timeout=0.2)
                self.connected = True
                sys.stderr.write(f"[peripheral_bridge] open {self.device} @ {self.baud}\n")
                while not self._stop.is_set():
                    data = self._ser.read(256)
                    if data:
                        self._ingest(data)
            except Exception as e:
                self.connected = False
                sys.stderr.write(f"[peripheral_bridge] {self.device}: {e}; retry in 2s\n")
                time.sleep(2)
            finally:
                try:
                    if self._ser:
                        self._ser.close()
                except Exception:
                    pass
                self.connected = False


def make_app(reader: SerialReader):
    from flask import Flask, request, Response, jsonify
    app = Flask(__name__)

    @app.get("/healthz")
    def healthz():
        s = reader.stats()
        s["ok"] = s["connected"]
        return jsonify(s), (200 if s["connected"] else 503)

    @app.get("/raw")
    def raw():
        n = min(max(int(request.args.get("n", 256)), 1), 4096)
        return jsonify({"hex": binascii.hexlify(reader.recent_raw(n)).decode(), "n": n})

    @app.get("/lines")
    def lines():
        n = min(max(int(request.args.get("n", 20)), 1), 200)
        return jsonify({"lines": reader.recent_lines(n)})

    @app.post("/write")
    def write():
        body = request.get_data() or b""
        if request.args.get("hex") == "1":
            try:
                body = binascii.unhexlify(body.strip())
            except Exception:
                return jsonify({"ok": False, "error": "bad hex"}), 400
        n = reader.write(body)
        return jsonify({"ok": n > 0, "written": n})

    @app.get("/stream")
    def stream():
        def gen():
            last = 0
            while True:
                with reader._lock:
                    total = reader.bytes_in
                    buf = bytes(reader._ring)
                if total != last:
                    chunk = buf[-(total - last):] if total - last <= len(buf) else buf
                    last = total
                    yield binascii.hexlify(chunk).decode() + "\n"
                time.sleep(0.1)
        return Response(gen(), mimetype="text/plain")

    return app


def main():
    if not PERIPH_DEVICE:
        sys.stderr.write("[peripheral_bridge] PERIPH_DEVICE not set\n")
        sys.exit(2)
    reader = SerialReader(PERIPH_DEVICE, PERIPH_BAUD)
    reader.start()
    app = make_app(reader)
    app.run(host="0.0.0.0", port=PERIPH_PORT, threaded=True)


if __name__ == "__main__":
    main()
