#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
if [[ $EUID -ne 0 ]]; then echo "Run with sudo."; exit 1; fi
log=$(mktemp /var/log/traffic-monitor-install.XXXXXX)
work=$(mktemp -d)
exec 3>&1 4>&2
exec >>"$log" 2>&1
progress() { printf '\r[%-25s] %3d%%' "$(printf '%*s' "$(($1/4))" '' | tr ' ' '#')" "$1" >&3; }
trap 'r=$?; rm -rf "$work"; if ((r)); then printf "\nInstallation failed. Log: %s\n" "$log" >&3; fi' EXIT
progress 0
had_vnstat=0
command -v vnstat >/dev/null && had_vnstat=1
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends vnstat python3 iproute2 openssl curl ca-certificates tzdata
if (( !had_vnstat )); then systemctl disable --now vnstat.service || true; fi
python3 -c 'from zoneinfo import ZoneInfo; ZoneInfo("Asia/Tehran")'
if [[ -n ${NIC:-} ]]; then nic=$NIC; else nic=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}'); fi
[[ -n "$nic" ]] || nic=$(ip -6 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
[[ "$nic" =~ ^[a-zA-Z0-9_.:-]+$ && "$nic" != lo && -r "/sys/class/net/$nic/statistics/rx_bytes" ]]
kind=$(ip -d -j link show dev "$nic" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0].get("linkinfo",{}).get("info_kind",""))')
case "$kind" in gre|gretap|ip6gre|ip6gretap|ipip|sit|wireguard|tun|vxlan|geneve|vti|vti6) echo "Default route uses a tunnel; set NIC to the WAN interface."; exit 1;; esac
progress 25
base=https://raw.githubusercontent.com/yas-xray/traffic-monitor/main
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
for f in app.py index.html; do
    if [[ -f "$here/$f" ]]; then cp "$here/$f" "$work/$f"; else curl -fsSL --retry 3 "$base/$f" -o "$work/$f"; fi
done
python3 -m py_compile "$work/app.py"
id trafficweb >/dev/null 2>&1 || useradd --system --user-group --no-create-home --shell /usr/sbin/nologin trafficweb
install -d -m 755 /opt/traffic-monitor-web
install -d -m 750 -o trafficweb -g trafficweb /var/lib/traffic-monitor-web
install -d -m 750 -o root -g trafficweb /etc/traffic-monitor-web
envfile=/etc/traffic-monitor-web/panel.env
if [[ ! -s "$envfile" ]]; then
    port=$(python3 - <<'PY'
import secrets,socket
for i in range(500):
    p=20000+secrets.randbelow(40000)
    with socket.socket() as s:
        try: s.bind(('0.0.0.0',p))
        except OSError: continue
        print(p); break
else: raise SystemExit('No available port')
PY
)
    key=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')
    printf 'NIC=%s\nPORT=%s\nKEY=%s\n' "$nic" "$port" "$key" > "$envfile"
else
    port=$(sed -n 's/^PORT=//p' "$envfile")
    key=$(sed -n 's/^KEY=//p' "$envfile")
    nic=$(sed -n 's/^NIC=//p' "$envfile")
fi
chmod 600 "$envfile"
ipaddr=$(ip -4 -o addr show dev "$nic" scope global | awk 'NR==1{split($4,a,"/");print a[1]}')
if [[ ! -s /etc/traffic-monitor-web/server.key || ! -s /etc/traffic-monitor-web/server.crt ]]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj '/CN=Traffic Monitor' ${ipaddr:+-addext subjectAltName=IP:$ipaddr} -keyout /etc/traffic-monitor-web/server.key -out /etc/traffic-monitor-web/server.crt
    chown root:trafficweb /etc/traffic-monitor-web/server.key /etc/traffic-monitor-web/server.crt
    chmod 640 /etc/traffic-monitor-web/server.key /etc/traffic-monitor-web/server.crt
fi
install -m 644 "$work/app.py" "$work/index.html" /opt/traffic-monitor-web/
progress 60
cat >/etc/systemd/system/traffic-monitor-web.service <<'UNIT'
[Unit]
Description=Traffic Monitor
After=network.target
[Service]
User=trafficweb
Group=trafficweb
StateDirectory=traffic-monitor-web
StateDirectoryMode=0750
EnvironmentFile=/etc/traffic-monitor-web/panel.env
Environment=TZ=Asia/Tehran
ExecStart=/usr/bin/python3 /opt/traffic-monitor-web/app.py
Restart=on-failure
RestartSec=3
KillMode=mixed
TimeoutStopSec=25
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/traffic-monitor-web.service
systemctl daemon-reload
systemctl enable traffic-monitor-web
systemctl restart traffic-monitor-web
progress 80
ok=0
for i in $(seq 1 20); do
    if systemctl is-active --quiet traffic-monitor-web && curl -kfSs --max-time 2 "https://127.0.0.1:$port/$key" -o "$work/check" && grep -q '<title>Traffic Monitor</title>' "$work/check"; then ok=1; break; fi
    sleep 1
done
if (( !ok )); then journalctl -u traffic-monitor-web -n 50 --no-pager; exit 1; fi
progress 100
printf '\nPanel URL: https://%s:%s/%s\n' "${ipaddr:-SERVER_IP}" "$port" "$key" >&3
printf 'Keep this link private. The self-signed certificate may trigger a browser warning.\n' >&3
