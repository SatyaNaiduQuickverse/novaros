# pi_connectivity — cellular + WiFi dual-uplink for the drone Pi

A host-level NetworkManager configuration module that gives the drone Pi
**continuous internet** by combining a USB cellular modem with the
on-board WiFi. Both interfaces stay up concurrently; the Linux kernel
picks one per outgoing connection based on route metrics.

## Design

```
┌─────────────────────────────────────────────────────────────────────┐
│                      LINUX KERNEL ROUTING TABLE                     │
│                                                                     │
│  default via <wifi-gw>   dev wlan0  metric  600    ← lower wins     │
│  default via <jio-gw>    dev wwan0  metric 1050    ← fallback       │
└─────────────────────────────────────────────────────────────────────┘
              │                                  │
              ▼                                  ▼
     ┌──────────────────┐               ┌───────────────────┐
     │   Pi 5 Broadcom  │               │   SIM7600 USB     │
     │   WiFi radio     │               │   cellular modem  │
     │   (local AP)     │               │   (carrier data)  │
     └──────────────────┘               └───────────────────┘
```

The kernel uses the **lowest-metric** default route. When both
interfaces are up, WiFi (metric 600) wins. When WiFi is out of range
(in flight), cellular is the only default route present, so it wins by
default — the metric value never matters in the air.

**No application-side awareness.** Every NovaROS service, every Docker
container, every standard `curl` call — they all open sockets normally
and the kernel picks the right interface transparently.

## Why WiFi-preferred at the bench, cellular in flight?

Two separate use cases for the same Pi:

* **Bench (dev lab):** WiFi from the home AP is up, cellular is up. Dev
  tools (Claude, GitHub, package managers) need to use the home line
  because some are geo-restricted on Indian cellular IPs. WiFi wins by
  metric.
* **Flight (field):** no WiFi AP in range — wlan0 has no default route.
  Cellular is the only uplink, and it carries everything (control,
  telemetry, video, OTA). No code change between the two cases.

Cellular is still architecturally **the production uplink** — the
module is designed around it (carrier env files, modem mode selection,
data-bearer recovery, signal monitoring). The metric values are just
the bench-vs-flight tiebreaker.

## Layout

```
pi_connectivity/
├── README.md                          this file
├── install.sh                         top-level installer (idempotent)
├── carriers/
│   └── jio.env                        APN + carrier settings for Jio India
├── profiles/
│   └── jio-cellular.nmconnection.tmpl NetworkManager profile template
├── lib/
│   ├── apply-profile.sh               install a carrier's NM profile from
│   │                                    template + carriers/<name>.env
│   ├── set-metrics.sh                 enforce wifi route-metric so the
│   │                                    cellular-vs-wifi tiebreaker is
│   │                                    deterministic at the bench
│   ├── set-modem-modes.sh             tell the modem to prefer 4G/LTE
│   ├── recover-bearer.sh              detect + heal the Jio "default-attach
│   │                                    only" bearer trap after re-attach
│   ├── status.sh                      report current state (interfaces,
│   │                                    routes, signal, default-route owner)
│   └── common.sh                      shared shell helpers (logging, etc.)
└── tests/
    └── failover-test.sh               bring cellular down, verify wifi
                                          takes over; bring it back up,
                                          verify cellular regains primary
```

## How to use it

**Install** (idempotent — runs cleanly on a fresh Pi or as a re-apply):

```bash
sudo ./pi_connectivity/install.sh jio
```

That single command:

1. Validates ModemManager and NetworkManager are running.
2. Sets the modem to prefer 4G/LTE (carrier-configurable).
3. Generates the NM connection profile from the template + carrier env.
4. Installs the profile under `/etc/NetworkManager/system-connections/`.
5. Sets `ipv4.route-metric=1050` on cellular, `=600` on every wifi.
6. Marks cellular as `autoconnect=yes` so it survives reboot.
7. Activates the cellular connection.
8. Verifies the data bearer is healthy — if Jio left the modem with
   only the LTE-attach bearer (a recurring quirk), runs the recovery
   sequence (`mmcli simple-disconnect` + `simple-connect`) to force
   a real data bearer.
9. Prints the resulting routing table.

**Check state at any time:**

```bash
./pi_connectivity/lib/status.sh
```

**Remove** (full revert):

```bash
sudo nmcli connection delete jio-cellular
# wlan0 metric drops back to NM default automatically next reconnect
```

## Supported carriers

- `jio` — Reliance Jio India (APN: `jionet`)

Add a new carrier by dropping `carriers/<name>.env` with the right APN
and (optionally) username/password. The same install script and profile
template handle all of them.

## Caveats

- IPv6 is disabled on cellular by default (most Indian carriers give
  IPv4-only on data plans; enabling IPv6 here would add complexity
  for zero benefit).
- DNS from both interfaces is merged by `systemd-resolved` (if present)
  or NetworkManager's internal DNS plugin. No manual `/etc/resolv.conf`
  edits.
- `wwan0` uses QMI (Qualcomm Modem Interface) via `qmi_wwan` kernel
  driver. Faster and more reliable than PPP. ModemManager picks this
  automatically for SIM7600.
- This module does NOT manage Tailscale, fibre-link, ELRS, or any of
  the application transports. Those are managed elsewhere by design —
  this is only the "general internet" transport layer.

## Files NOT touched by this module

- `/etc/network/interfaces`
- `/etc/resolv.conf`
- existing NM profiles (other than setting their `ipv4.route-metric`
  on the wifi connections — that's the one cross-cutting change)
- any service in the NovaROS application stack
