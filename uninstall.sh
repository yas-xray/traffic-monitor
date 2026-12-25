#!/usr/bin/env bash
set -euo pipefail
if [[ $EUID -ne 0 ]]; then echo "Run with sudo."; exit 1; fi
if systemctl cat traffic-monitor-web.service >/dev/null 2>&1; then
    systemctl disable --now traffic-monitor-web.service
fi
rm -f /etc/systemd/system/traffic-monitor-web.service
systemctl daemon-reload
rm -rf -- /opt/traffic-monitor-web /etc/traffic-monitor-web /var/lib/traffic-monitor-web
rm -f -- /var/log/traffic-monitor-install.*
if id trafficweb >/dev/null 2>&1; then userdel trafficweb; fi
echo "Traffic Monitor removed."
