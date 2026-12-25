#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
if [[ $EUID -ne 0 ]]; then echo "Run with sudo."; exit 1; fi
if [[ ! -r /etc/os-release ]]; then echo "Ubuntu required."; exit 1; fi
. /etc/os-release
if [[ "${ID:-}" != ubuntu ]] || ! dpkg --compare-versions "${VERSION_ID:-0}" ge 16.04; then
    echo "Ubuntu 16.04 or newer required."; exit 1
fi
if ! command -v systemctl >/dev/null; then echo "systemd required."; exit 1; fi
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
apt-get install -y --no-install-recommends python3 iproute2 openssl curl ca-certificates tzdata
[[ -r /usr/share/zoneinfo/Asia/Tehran ]]
python3 -c 'import sys; assert sys.version_info >= (3,5)'
install -d -m 755 /opt/traffic-monitor-web/bin
export PATH="/opt/traffic-monitor-web/bin:$PATH"
if ! command -v vnstat >/dev/null; then
    apt-get install -y --no-install-recommends vnstat || true
    if (( !had_vnstat )); then systemctl disable --now vnstat.service || true; fi
fi
version=$(vnstat --version 2>/dev/null | sed -n 's/.*[vV][nN][sS]tat \([0-9][0-9.]*\).*/\1/p' | head -1 || true)
if ! command -v vnstatd >/dev/null || ! dpkg --compare-versions "${version:-0}" ge 2.9; then
    apt-get install -y --no-install-recommends make gcc libc6-dev libsqlite3-dev pkg-config
    curl -fsSL --retry 3 https://humdi.net/vnstat/vnstat-2.13.tar.gz -o "$work/vnstat.tar.gz"
    printf '%s  %s\n' c9fe19312d1ec3ddfbc4672aa951cf9e61ca98dc14cad3d3565f7d9803a6b187 "$work/vnstat.tar.gz" | sha256sum -c -
    tar -xzf "$work/vnstat.tar.gz" -C "$work"
    (cd "$work/vnstat-2.13"; ./configure --disable-image-output; make -j2)
    install -m 755 "$work/vnstat-2.13/src/vnstat" "$work/vnstat-2.13/src/vnstatd" /opt/traffic-monitor-web/bin/
fi
if [[ -n ${NIC:-} ]]; then nic=$NIC; else nic=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}'); fi
[[ -n "$nic" ]] || nic=$(ip -6 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
[[ "$nic" =~ ^[a-zA-Z0-9_.:-]+$ && "$nic" != lo && -r "/sys/class/net/$nic/statistics/rx_bytes" ]]
if ip -d -j link show dev "$nic" >/dev/null 2>&1; then
    kind=$(ip -d -j link show dev "$nic" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0].get("linkinfo",{}).get("info_kind",""))')
    case "$kind" in gre|gretap|ip6gre|ip6gretap|ipip|sit|wireguard|tun|vxlan|geneve|vti|vti6) echo "Default route uses a tunnel; set NIC to the WAN interface."; exit 1;; esac
elif ip -d link show dev "$nic" | grep -Eq 'link/(gre|ipip|sit|none)|(^|[[:space:]])(gre|gretap|ip6gre|ip6gretap|ipip|sit|wireguard|tun|vxlan|geneve|vti|vti6)[[:space:]]'; then
    echo "Default route uses a tunnel; set NIC to the WAN interface."; exit 1
fi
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
import random,socket
rng=random.SystemRandom()
for i in range(500):
    p=20000+rng.randrange(40000)
    with socket.socket() as s:
        try: s.bind(('0.0.0.0',p))
        except OSError: continue
        print(p); break
else: raise SystemExit('No available port')
PY
)
    key=$(python3 -c 'import os,base64; print(base64.urlsafe_b64encode(os.urandom(24)).decode().rstrip("="))')
    printf 'NIC=%s\nPORT=%s\nKEY=%s\n' "$nic" "$port" "$key" > "$envfile"
else
    port=$(sed -n 's/^PORT=//p' "$envfile")
    key=$(sed -n 's/^KEY=//p' "$envfile")
    nic=$(sed -n 's/^NIC=//p' "$envfile")
fi
chmod 600 "$envfile"
ipaddr=$(ip -4 -o addr show dev "$nic" scope global | awk 'NR==1{split($4,a,"/");print a[1]}')
if [[ ! -s /etc/traffic-monitor-web/server.key || ! -s /etc/traffic-monitor-web/server.crt ]]; then
    printf '[req]\ndistinguished_name=dn\nprompt=no\nx509_extensions=ext\n[dn]\nCN=Traffic Monitor\n[ext]\nbasicConstraints=critical,CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:%s\n' "${ipaddr:-127.0.0.1}" > "$work/tls.conf"
    openssl req -x509 -newkey rsa:2048 -nodes -days 825 -config "$work/tls.conf" -keyout /etc/traffic-monitor-web/server.key -out /etc/traffic-monitor-web/server.crt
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
Environment=STATE_DIRECTORY=/var/lib/traffic-monitor-web
Environment=PATH=/opt/traffic-monitor-web/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EnvironmentFile=/etc/traffic-monitor-web/panel.env
Environment=TZ=Asia/Tehran
ExecStart=/usr/bin/python3 /opt/traffic-monitor-web/app.py
Restart=on-failure
RestartSec=3
KillMode=mixed
TimeoutStopSec=25
NoNewPrivileges=yes
ProtectSystem=full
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
