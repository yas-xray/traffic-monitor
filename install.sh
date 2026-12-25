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
export DEBIAN_FRONTEND=noninteractive
if ! command -v curl >/dev/null || ! command -v ip >/dev/null || [[ ! -r /etc/ssl/certs/ca-certificates.crt ]]; then
    apt-get update
    apt-get install -y --no-install-recommends iproute2 curl ca-certificates
fi
envfile=/etc/traffic-monitor-web/panel.env
if [[ -s "$envfile" ]]; then NIC=$(sed -n 's/^NIC=//p' "$envfile"); fi
if [[ -n ${NIC:-} ]]; then nic=$NIC; else nic=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}'); fi
[[ -n "$nic" ]] || nic=$(ip -6 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
[[ "$nic" =~ ^[a-zA-Z0-9_.:-]+$ && "$nic" != lo && -r "/sys/class/net/$nic/statistics/rx_bytes" ]]
if ip -d link show dev "$nic" | grep -Eq 'link/(gre|ipip|sit|none)|(^|[[:space:]])(gre|gretap|ip6gre|ip6gretap|ipip|sit|wireguard|tun|vxlan|geneve|vti|vti6)[[:space:]]'; then
    echo "Default route uses a tunnel; set NIC to the WAN interface." >&3; exit 1
fi
progress 25
revision=5e12ca635621daad1e5e69e7cbcd18482d1e57a6
base=https://raw.githubusercontent.com/yas-xray/traffic-monitor/$revision
download() {
    local path=$1 target=$2
    printf 'Downloading %s\n' "$base/$path"
    if ! curl -fsSL --retry 2 --connect-timeout 15 --max-time 120 "$base/$path" -o "$target"; then
        printf 'Trying GitHub fallback for %s\n' "$path"
        curl -fsSL --retry 2 --connect-timeout 15 --max-time 120 "https://github.com/yas-xray/traffic-monitor/raw/$revision/$path" -o "$target"
    fi
}
case "$(uname -m)" in
    x86_64) arch=amd64; sha=5a5a2ca2a09667bda06a53247d2805f90f1df68d184e5db0381d6c9a3a1a4e83;;
    aarch64|arm64) arch=arm64; sha=c97c613f3b0c0324cfecac42053f40b46ec2e204dfacedad4a5f74aa10994b3e;;
    i386|i486|i586|i686) arch=386; sha=70fb82bb9781bce91ea546b58face3c35bdd0ea91f65e618f7d836e88b20f4f8;;
    armv6l|armv7l) arch=arm; sha=fcdecfa1de857cc46fe6f17ca673ea568faa085af832b29351c77233e7d3cb22;;
    *) echo "Unsupported CPU architecture." >&3; exit 1;;
esac
download "dist/traffic-monitor-linux-$arch.gz" "$work/traffic-monitor.gz"
printf '%s  %s\n' "$sha" "$work/traffic-monitor.gz" | sha256sum -c -
gzip -dc "$work/traffic-monitor.gz" > "$work/traffic-monitor"
chmod 755 "$work/traffic-monitor"
progress 40
# Fetch the one-time migrator only for installations with old data.
if [[ -f /var/lib/traffic-monitor-web/vnstat.conf && ! -f /var/lib/traffic-monitor-web/history/legacy-imported ]]; then
    download migrate.py "$work/migrate.py"
fi

id trafficweb >/dev/null 2>&1 || useradd --system --user-group --no-create-home --shell /usr/sbin/nologin trafficweb
install -d -m 755 /opt/traffic-monitor-web
install -d -m 750 -o trafficweb -g trafficweb /var/lib/traffic-monitor-web
install -d -m 750 -o root -g trafficweb /etc/traffic-monitor-web
envfile=/etc/traffic-monitor-web/panel.env
if [[ ! -s "$envfile" ]]; then
    port=
    for i in $(seq 1 500); do
        p=$((20000 + RANDOM % 40000))
        if ! ss -ltn | awk '{print $4}' | grep -Eq ":$p$"; then port=$p; break; fi
    done
    [[ -n "$port" ]]
    key=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    printf 'NIC=%s\nPORT=%s\nKEY=%s\n' "$nic" "$port" "$key" > "$envfile"
else
    port=$(sed -n 's/^PORT=//p' "$envfile")
    key=$(sed -n 's/^KEY=//p' "$envfile")
    nic=$(sed -n 's/^NIC=//p' "$envfile")
fi
chmod 600 "$envfile"
ipaddr=$(ip -4 -o addr show dev "$nic" scope global | awk 'NR==1{split($4,a,"/");print a[1]}')
# Stop the old collector before importing its final counters. Old database
# remains as a backup; the new service never opens it.
if [[ -f /var/lib/traffic-monitor-web/vnstat.conf && ! -f /var/lib/traffic-monitor-web/history/legacy-imported ]]; then
    systemctl stop traffic-monitor-web || true
    install -m 644 "$work/migrate.py" /opt/traffic-monitor-web/migrate.py
    if ! command -v python3 >/dev/null || ! runuser -u trafficweb -- env NIC="$nic" STATE_DIRECTORY=/var/lib/traffic-monitor-web python3 /opt/traffic-monitor-web/migrate.py; then
        echo "Legacy import failed; old history is preserved. See $log." >&3
        systemctl start traffic-monitor-web || true
        exit 1
    fi
fi
install -m 755 "$work/traffic-monitor" /opt/traffic-monitor-web/traffic-monitor
progress 60
cat >/etc/systemd/system/traffic-monitor-web.service <<'UNIT'
[Unit]
Description=Traffic Monitor
After=network.target
[Service]
User=trafficweb
Group=trafficweb
Environment=STATE_DIRECTORY=/var/lib/traffic-monitor-web
EnvironmentFile=/etc/traffic-monitor-web/panel.env
Environment=TZ=Asia/Tehran
ExecStart=/opt/traffic-monitor-web/traffic-monitor
Restart=on-failure
RestartSec=3
KillMode=control-group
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
    if systemctl is-active --quiet traffic-monitor-web && curl -fSs --max-time 2 "http://127.0.0.1:$port/$key" -o "$work/check" && grep -q '<title>Traffic Monitor</title>' "$work/check" && curl -fsS --max-time 2 "http://127.0.0.1:$port/$key?daily=1" | grep -q '"rows"'; then ok=1; break; fi
    sleep 1
done
if (( !ok )); then journalctl -u traffic-monitor-web -n 50 --no-pager; exit 1; fi
rm -f /etc/traffic-monitor-web/server.key /etc/traffic-monitor-web/server.crt /opt/traffic-monitor-web/app.py /opt/traffic-monitor-web/index.html /opt/traffic-monitor-web/migrate.py
rm -rf /opt/traffic-monitor-web/bin /opt/traffic-monitor-web/__pycache__
progress 100
printf '\nPanel URL: http://%s:%s/%s\n' "${ipaddr:-SERVER_IP}" "$port" "$key" >&3
printf 'Keep this link private. HTTP is unencrypted.\n' >&3
