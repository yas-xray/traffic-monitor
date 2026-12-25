import csv
import hmac
import json
import logging
import os
import signal
import subprocess
import sys
import threading
import time
from datetime import date, datetime, timedelta
from pathlib import Path
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn
from urllib.parse import urlsplit, parse_qs

os.environ['TZ'] = 'Asia/Tehran'
time.tzset()
root = Path(os.environ.get('STATE_DIRECTORY', '/var/lib/traffic-monitor-web'))
nic = os.environ.get('NIC', '')
prefix = '/' + os.environ.get('KEY', '')
lock = threading.RLock()
stop = threading.Event()


def atomic(path, write):
    tmp = path.with_suffix(path.suffix + '.tmp')
    with tmp.open('w', newline='') as f:
        write(f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(str(tmp), str(path))


class History:
    def __init__(self, path):
        self.path = path
        self.path.mkdir(exist_ok=True)
        self.rows = {}
        self.keep = 0
        cfg = path / 'retention'
        if cfg.exists():
            self.keep = int(cfg.read_text())
        for file in sorted(path.glob('????-??.csv')):
            with file.open(newline='') as f:
                for day, hour, rx, tx in csv.reader(f):
                    d = date.fromisoformat(day) if hasattr(date, 'fromisoformat') else datetime.strptime(day, '%Y-%m-%d').date()
                    h, r, t = int(hour), int(rx), int(tx)
                    if str(d)[:7] != file.stem or not -1 <= h <= 23 or min(r,t) < 0:
                        raise ValueError('Invalid history row')
                    self.rows.setdefault(day, {})[h] = [r,t]

    def write_month(self, month):
        path = self.path / (month + '.csv')
        entries = [(d,h,v[0],v[1]) for d, hours in sorted(self.rows.items())
                   if d.startswith(month) for h,v in sorted(hours.items())]
        if entries:
            atomic(path, lambda f: csv.writer(f).writerows(entries))
        elif path.exists():
            path.unlink()

    def put(self, day, hour, rx, tx):
        key = str(day)
        hours = self.rows.setdefault(key,{})
        if hour in hours:
            return False
        hours[hour] = [rx,tx]
        try:
            self.write_month(key[:7])
        except Exception:
            del hours[hour]
            if not hours: del self.rows[key]
            raise
        return True

    def prune(self, today):
        if not self.keep:
            return
        cutoff = str(today - timedelta(days=self.keep))
        removed = {d:v for d,v in self.rows.items() if d < cutoff}
        for d in removed: del self.rows[d]
        try:
            for month in sorted({d[:7] for d in removed}):
                self.write_month(month)
        except Exception:
            self.rows.update(removed)
            raise

    def set_keep(self, n, today):
        atomic(self.path / 'retention', lambda f: f.write(str(n)))
        self.keep = n
        self.prune(today)

    def daily(self):
        # -1 is the daily-only remainder imported from old vnStat data.
        return {d:[sum(v[0] for v in hours.values()),sum(v[1] for v in hours.values())]
                for d,hours in self.rows.items()}

    def hours(self, day):
        return {h:v for h,v in self.rows.get(day,{}).items() if h >= 0}


def migrate(history):
    # One-time import only; vnStat is never called by the running panel.
    cfg = root/'vnstat.conf'
    marker = history.path/'legacy-imported'
    if marker.exists() or not cfg.exists():
        return
    binpath = '/opt/traffic-monitor-web/bin/vnstat'
    binary = binpath if os.path.isfile(binpath) else 'vnstat'
    def read(mode):
        raw = subprocess.check_output([binary,'--config',str(cfg),'-i',nic,'--json',mode,'0'],timeout=60)
        return next(i['traffic'] for i in json.loads(raw.decode())['interfaces'] if i['name']==nic)
    daily, hourly = read('d').get('day',[]), read('h').get('hour',[])
    today = date.today()
    current = datetime.now().hour
    old = {}
    for item in hourly:
        d = date(**item['date'])
        h = item['time']['hour']
        if d < today or (d == today and h < current):
            old.setdefault(str(d),{})[h] = [item['rx'],item['tx']]
    for item in daily:
        d = date(**item['date'])
        if d >= today: continue
        hours = old.setdefault(str(d),{})
        residue = [max(0,item[k]-sum(v[i] for v in hours.values())) for i,k in enumerate(('rx','tx'))]
        if residue != [0,0] or not hours:
            hours[-1] = residue
    for d,hours in old.items():
        dest = history.rows.setdefault(d,{})
        for h,v in hours.items(): dest.setdefault(h,v)
    for month in sorted({d[:7] for d in old}):
        history.write_month(month)
    if not (history.path/'retention').exists():
        for line in cfg.read_text().splitlines():
            if line.startswith('DailyDays '):
                history.set_keep(max(0,int(line.split()[1])),today)
                break
    atomic(marker,lambda f:f.write('ok\n'))



if __name__ == '__main__':
    migrate(History(root/'history'))
