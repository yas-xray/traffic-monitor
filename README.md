# Traffic Monitor

Lightweight traffic dashboard for Ubuntu. Native Go service, hourly kernel counters, CSV history. No database or vnStat required.

## Install / Update

```bash
curl -fsSLo install.sh https://raw.githubusercontent.com/yas-xray/traffic-monitor/main/install.sh && sudo bash install.sh
```

Ubuntu 16.04 or newer, systemd. Supports x86_64, ARM64, x86 and ARMv6/v7. The Go compiler is downloaded temporarily during installation and removed afterward.

- RX/TX by hour and day (Tehran time, midnight to midnight)
- 7 days, 30 days, 90 days or all recorded days
- Configurable retention, 0 = unlimited
- HTTP with a private access URL

The first reading is a baseline. No historical traffic is counted on installation. The current hour appears after it ends. Traffic between restarts or missed samples may be lost. Existing vnStat history is imported on update; the old database remains as a backup. HTTP is unencrypted; keep the URL private.

## Uninstall

```bash
curl -fsSLo uninstall.sh https://raw.githubusercontent.com/yas-xray/traffic-monitor/main/uninstall.sh && sudo bash uninstall.sh
```

Removes the panel and its history.
