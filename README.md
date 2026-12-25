# Traffic Monitor

Lightweight self-hosted server traffic dashboard, built around vnStat. Persian interface with light and dark themes inspired by Yas Tunnel's palette.

## Install on Ubuntu 22.04+ / Debian 12+

Requires systemd, root/sudo, an internet connection and vnStat 2.9+.

```bash
curl -fsSLo traffic-monitor-install.sh https://raw.githubusercontent.com/yas-xray/traffic-monitor/main/install.sh && sudo bash traffic-monitor-install.sh
```

The installer shows a progress bar and prints your unique HTTPS URL when the panel responds. A random available port from 20000–59999 and a cryptographically random access path are generated once, then kept on reinstall. The URL itself grants access. Keep it secret. The locally issued TLS certificate will trigger a warning unless you trust it or configure a trusted certificate. Restrict the port to your management IP where possible. If the server is behind NAT, replace the printed IP with its publicly reachable IP.

To choose a different WAN interface before the first installation:

```bash
sudo NIC=ens3 bash traffic-monitor-install.sh
```

The selected interface includes GRE traffic that traverses it; monitoring the tunnel interface separately would double count. System timezone is unchanged.

## Usage

- Daily traffic from midnight to midnight, Asia/Tehran, shown in Solar Hijri dates.
- Select a day in the chart or table to see 24 hourly slots, RX/TX and totals.
- Navigate to earlier dates or select a specific date in the calendar.
- Missing observations appear as dashes. Hourly history begins when enabled; the app cannot recreate old hourly readings from daily totals.
- Settings: 0 retains all collected daily and hourly observations. 5 retains today and the previous 5 days. Native vnStat retention applies after reload/maintenance; deleted data cannot be recovered.
- Counter update every 10 seconds, database save every minute, dashboard refresh every 30 seconds.

## Update

Run the install command again. Existing settings, port, secret URL and historical data for this version remain. This version uses its own service and database. Older custom versions (e.g. traffic-monitor-vnstat) are left intact; their database is not automatically transferred.

## Manage

```bash
sudo systemctl status traffic-monitor-web
sudo systemctl restart traffic-monitor-web
sudo journalctl -u traffic-monitor-web -n 50 --no-pager
```

The private access settings are stored in /etc/traffic-monitor-web/panel.env (root only), the database under /var/lib/traffic-monitor-web, and TLS files under /etc/traffic-monitor-web. To replace the certificate, provide your trusted certificate and key at server.crt and server.key in the TLS directory, with group trafficweb able to read them, then restart the service.

The application uses a private vnStat daemon and Python's standard library. The source code includes no personal password, token or server IP.

## Verification

Installer shell syntax, Python and JavaScript syntax, and HTTPS API behavior (including hourly query and retention controls) were checked using a simulated vnStat backend. Full native Ubuntu installation and browser rendering still require validation on a real machine.
