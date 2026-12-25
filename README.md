# Traffic Monitor

A lightweight vnStat web dashboard for Ubuntu.

## Install / Update

```bash
curl -fsSLo install.sh https://raw.githubusercontent.com/yas-xray/traffic-monitor/main/install.sh && sudo bash install.sh
```

Ubuntu 16.04+ (including 26.x), systemd, Python 3.5+. Older releases require working APT sources. vnStat 2.13 is built locally if the installed version is older than 2.9.

The installer prints a private HTTP URL with a random port and access key. Keep it private. HTTP is unencrypted; restrict access to trusted networks.

## Features

- Daily RX/TX chart and hourly details
- Tehran timezone and Persian calendar
- Configurable data retention
- Light and dark themes

## Service

```bash
systemctl status traffic-monitor-web
```

## Uninstall

```bash
curl -fsSLo uninstall.sh https://raw.githubusercontent.com/yas-xray/traffic-monitor/main/uninstall.sh && sudo bash uninstall.sh
```

Removes the panel and its history. System-wide vnStat packages are left in place.
