#!/usr/bin/env python3
"""Tests for secure_store (SEC-AR at-rest encryption).

Standalone — no ROS/hardware deps. Run either way:
    python3 test_secure_store.py        # plain runner
    pytest test_secure_store.py         # under pytest
"""
import json
import os
import tempfile

import secure_store as ss


# ── master key ───────────────────────────────────────────────────────

def test_master_key_perms_and_clobber():
    d = tempfile.mkdtemp()
    kf = os.path.join(d, "master.key")
    ss.generate_master_key(kf)
    assert os.path.exists(kf)
    assert (os.stat(kf).st_mode & 0o777) == 0o600
    assert len(open(kf, "rb").read()) == 32
    try:
        ss.generate_master_key(kf)
        assert False, "should refuse to overwrite"
    except ss.AtRestError:
        pass


# ── primitive round-trip + adversarial ───────────────────────────────

def _key():
    d = tempfile.mkdtemp()
    kf = os.path.join(d, "master.key")
    ss.generate_master_key(kf)
    return ss.load_master_key(kf), kf


def test_roundtrip_and_magic():
    m, _ = _key()
    pt = json.dumps({"KP": 0.35, "rf": 0xC0FFEE}).encode()
    blob = ss.encrypt(pt, "calibration", master=m)
    assert blob[:8] == b"NOVAENC1"           # watermark constant
    assert pt not in blob                     # no plaintext leak
    assert ss.decrypt(blob, expected_name="calibration", master=m) == pt


def test_failclosed_cases():
    m, _ = _key()
    blob = ss.encrypt(b"secret", "lbl", master=m)
    # wrong key
    _assert_fail(lambda: ss.decrypt(blob, master=os.urandom(32)))
    # tampered ciphertext
    bad = bytearray(blob); bad[-1] ^= 1
    _assert_fail(lambda: ss.decrypt(bytes(bad), master=m))
    # tampered header (AAD) — flip a byte in the salt region
    bad2 = bytearray(blob); bad2[18] ^= 1
    _assert_fail(lambda: ss.decrypt(bytes(bad2), master=m))
    # label mismatch
    _assert_fail(lambda: ss.decrypt(blob, expected_name="other", master=m))
    # bad magic
    _assert_fail(lambda: ss.decrypt(b"\x00" * 64, master=m))


def test_domain_separation():
    m, _ = _key()
    pt = b"same plaintext"
    a = ss.encrypt(pt, "label_a", master=m)
    b = ss.encrypt(pt, "label_b", master=m)
    assert a[8:] != b[8:]                      # different labels diverge


# ── load_tuning (fail-safe loader) ───────────────────────────────────

DEFAULTS_F = {"KP": 0.35, "KI": 0.08, "KD": 0.15, "I_LIMIT": 0.3}


def _provision(label, obj, master):
    d = tempfile.mkdtemp()
    blob = os.path.join(d, f"{label}.blob")
    src = os.path.join(d, "m.json")
    open(src, "wb").write(json.dumps(obj).encode())
    ss.encrypt_file(src, blob, label, master=master)
    return blob


def test_load_tuning_no_blob_is_dormant():
    m, kf = _key()
    out = ss.load_tuning("precision_land", DEFAULTS_F,
                        blob_path="/nope.blob", key_file=kf)
    assert out == DEFAULTS_F and out is not DEFAULTS_F


def test_load_tuning_override():
    m, kf = _key()
    blob = _provision("precision_land", {"KP": 0.49, "KI": 0.11}, m)
    out = ss.load_tuning("precision_land", DEFAULTS_F, blob_path=blob, key_file=kf)
    assert out == {"KP": 0.49, "KI": 0.11, "KD": 0.15, "I_LIMIT": 0.3}


def test_load_tuning_failsafe_on_tamper_and_wrongkey():
    m, kf = _key()
    blob = _provision("precision_land", {"KP": 0.49}, m)
    # tamper
    b = bytearray(open(blob, "rb").read()); b[-1] ^= 1; open(blob, "wb").write(bytes(b))
    assert ss.load_tuning("precision_land", DEFAULTS_F, blob_path=blob, key_file=kf) == DEFAULTS_F
    # wrong key
    blob2 = _provision("precision_land", {"KP": 0.49}, m)
    other = os.path.join(tempfile.mkdtemp(), "other.key"); ss.generate_master_key(other)
    assert ss.load_tuning("precision_land", DEFAULTS_F, blob_path=blob2, key_file=other) == DEFAULTS_F


def test_load_tuning_junk_values_dropped():
    m, kf = _key()
    junk = {"KP": 0.4, "EVIL": "rm -rf", "KI": True,
            "KD": float("nan"), "I_LIMIT": float("inf"), "BOGUS": 9}
    blob = _provision("precision_land", junk, m)
    out = ss.load_tuning("precision_land", DEFAULTS_F, blob_path=blob, key_file=kf)
    assert out == {"KP": 0.4, "KI": 0.08, "KD": 0.15, "I_LIMIT": 0.3}


def test_load_tuning_preserves_type():
    """int defaults must stay int (PWM fields); float stays float."""
    m, kf = _key()
    defaults = {"throttle_pwm_idle": 1100, "roll_expo": 0.3}
    blob = _provision("virtual_tx", {"throttle_pwm_idle": 1150.0, "roll_expo": 5}, m)
    out = ss.load_tuning("virtual_tx", defaults, blob_path=blob, key_file=kf)
    assert out["throttle_pwm_idle"] == 1150 and isinstance(out["throttle_pwm_idle"], int)
    assert out["roll_expo"] == 5.0 and isinstance(out["roll_expo"], float)


def test_load_tuning_no_master_key():
    out = ss.load_tuning("x", DEFAULTS_F,
                        blob_path="/nope.blob", key_file="/no/such/key")
    assert out == DEFAULTS_F


# ── helpers ──────────────────────────────────────────────────────────

def _assert_fail(fn):
    try:
        fn()
        assert False, "expected AtRestError"
    except ss.AtRestError:
        pass


if __name__ == "__main__":
    fns = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for fn in fns:
        fn()
        print(f"  PASS {fn.__name__}")
    print(f"\nALL {len(fns)} TESTS PASSED")
