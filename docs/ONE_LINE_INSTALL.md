# One-line install

Provision a fresh Raspberry Pi 5 with the full NovaROS stack in a single
command. This **wraps** the existing flow (`install.sh` + the Makefile) — it
changes nothing about how the app builds or runs; it just automates the manual
steps in [DEPLOY.md](../DEPLOY.md), including auto-detecting the per-board
hardware paths.

## The command

```bash
# public repo (or once made public):
curl -fsSL https://raw.githubusercontent.com/SatyaNaiduQuickverse/Nova-robotics-drone-control-1/main/bootstrap.sh | sudo bash

# private repo (supply a token; it is used only for the clone, then scrubbed):
curl -fsSL https://raw.githubusercontent.com/SatyaNaiduQuickverse/Nova-robotics-drone-control-1/main/bootstrap.sh | sudo GH_TOKEN=ghp_xxx bash
```

Pass flags through after `-s --`:

```bash
curl -fsSL .../bootstrap.sh | sudo bash -s -- --no-cellular --no-vision
```

## What it does (in order)

`bootstrap.sh` clones the repo into the invoking user's home, then runs
`scripts/provision.sh`, which:

1. **host prep** — `./install.sh` (apt, Docker, python venv, swap, etc.)
2. **udev rules** — installs the ESP32 ModemManager-ignore rule
3. **per-Pi hardware** — auto-detects the ELRS ESP serial and front camera and
   writes them into the compose/service/camera files (same edits DEPLOY.md
   step 7 does by hand; the FC is glob-auto and needs none)
4. **VTX boot config** — adds the composite-out lines (active after reboot)
5. **Hailo / vision** — installs `hailo-all`, loads `hailo_pci`
6. **cellular uplink** — ensures NetworkManager/ModemManager, runs
   `pi_connectivity/install.sh`
7. **preflight** — `make verify`
8. **build** — `make build` (~25–40 min, builds 6 images, pulls mongo)
9. **up** — `make up` (the 6-container production set)

Then it prints the container status and asks for a reboot. The stack is
already running; `restart: unless-stopped` brings it back after the reboot.

## Flags

| Flag | Effect |
|------|--------|
| `--skip-host` | don't run `install.sh` (host already prepped) |
| `--no-vtx` | skip analog-VTX boot config |
| `--no-vision` | skip Hailo NPU / vision |
| `--no-cellular` | skip the cellular uplink |
| `--carrier NAME` | cellular carrier (default `jio`) |
| `--auto-reboot` | reboot automatically at the end (default: prompt) |

Optional steps **skip gracefully** if the hardware/package isn't present
(e.g. no Hailo HAT, no modem) — they warn and continue.

## What is still manual (can't be scripted)

- Flashing the Pi OS image and first SSH (Pi Imager).
- Physically connecting the FC, ESP, cameras, Hailo HAT before running.
- Powering the **ELRS Tx in the right order** — only after `make up` and after
  `:5003 bytes_out` is climbing, or it enters scan-mode and needs a manual
  power-cycle (hardware quirk, not scriptable).
- The reboot at the end (or pass `--auto-reboot`).

## Adding Hailo or VTX later

If you install without a Hailo HAT or VTX (skipped, or absent), enable them
later with one command each — no full re-install:

```bash
# Hailo NPU / vision added later:
sudo ./scripts/enable_vision.sh           # install driver only
sudo ./scripts/enable_vision.sh --start   # install driver AND start vision
#   (the vision image is already built by 'make build', so this is just the
#    host driver + the opt-in container)

# Analog VTX wired later:
sudo ./scripts/enable_vtx.sh              # write boot config, then reboot yourself
sudo ./scripts/enable_vtx.sh --reboot     # write boot config and reboot now
#   (VTX needs a reboot for the composite connector to appear)
```

These are the **same** scripts the installer runs internally, so behaviour is
identical whether enabled at install time or later. Both are idempotent.

## Idempotent / re-runnable

Everything is safe to re-run: host prep is grep-guarded, the per-Pi config
re-detects and rewrites the same values, udev/boot-config/cellular steps skip
when already applied. Re-running `provision.sh --skip-host` is a quick way to
re-apply config + rebuild + bring up.

## After install

```bash
./scripts/system_health.sh          # full health check
make ps                             # container status
make up-with-vision                 # start vision (opt-in; thermal)
```

## Security note (current state)

For now the bootstrap is fetched over plain HTTPS and, for a private repo,
takes a `GH_TOKEN` on the command line (used only for the clone, then the git
remote is reset to a tokenless URL so nothing is persisted on disk). Hardening
to come later: a fine-grained read-only deploy token or a per-Pi deploy key so
no token is ever typed. Tracked as a follow-up.
