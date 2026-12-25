import os, json, subprocess, signal, threading, time, hmac, logging
from datetime import datetime, date, timedelta
from pathlib import Path
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn
from urllib.parse import urlsplit, parse_qs

os.environ['TZ']='Asia/Tehran'
time.tzset()
root=Path(os.environ.get('STATE_DIRECTORY','/var/lib/traffic-monitor-web'))
cfg=root/'vnstat.conf'
nic=os.environ['NIC']
prefix='/'+os.environ['KEY']
lock=threading.RLock()
daemon=None
cache={}
stop=threading.Event()
page=Path(__file__).with_name('index.html').read_bytes()

def configure(days):
    v=days or -1
    temp=cfg.with_suffix('.tmp')
    temp.write_text('''DatabaseDir "{root}"
UseUTC 0
PollInterval 5
UpdateInterval 10
SaveInterval 1
OfflineSaveInterval 1
DailyDays {v}
HourlyDays {v}
5MinuteHours 0
MonthlyMonths 0
YearlyYears 0
TopDayEntries 0
AlwaysAddNewInterfaces 0
TrafficlessEntries 1
MaxBandwidth 0
BandwidthDetection 0
UseLogging 0
'''.format(root=root,v=v))
    temp.replace(str(cfg))

def keep():
    return max(0,next(int(x.split()[1]) for x in cfg.read_text().splitlines() if x.startswith('DailyDays ')))

def run(*args):
    result=subprocess.run(['vnstat','--config',str(cfg),*args],stdout=subprocess.PIPE,stderr=subprocess.PIPE,universal_newlines=True,timeout=15)
    if result.returncode:
        raise RuntimeError((result.stdout+result.stderr)[:500])
    return result.stdout

def query(day=None):
    today=date.today()
    n=keep()
    cutoff=today-timedelta(days=n) if n else date.min
    if day and not cutoff<=day<=today:
        raise ValueError()
    args=['-i',nic,'--json','h' if day else 'd','0']
    if day:
        args+=['--begin',str(day),'--end',str(day)+' 23:59']
    raw=json.loads(run(*args))
    it=next(i for i in raw['interfaces'] if i['name']==nic)
    rows={}
    for item in it['traffic'].get('hour' if day else 'day',[]) or []:
        d=date(**item['date'])
        if d<cutoff or d>today or (day and d!=day): continue
        key=item['time']['hour'] if day else str(d)
        rows[key]=[item['rx'],item['tx']]
    updated=it.get('updated',{})
    stamp=updated.get('timestamp')
    if not stamp and updated.get('date'):
        stamp=datetime(**updated['date'],**updated.get('time',{})).timestamp()
    return dict(rows=rows,keep=n,today=str(today),active=bool(stamp and time.time()-stamp<180))

def query_hours(first,last):
    today=date.today()
    n=keep()
    cutoff=today-timedelta(days=n) if n else date.min
    if first>last or last>today or (last-first).days>7:
        raise ValueError()
    first=max(first,cutoff)
    if first>last:
        return {}
    raw=json.loads(run('-i',nic,'--json','h','0','--begin',str(first),'--end',str(last)+' 23:59'))
    it=next(i for i in raw['interfaces'] if i['name']==nic)
    result={str(first+timedelta(days=i)):{} for i in range((last-first).days+1)}
    for item in it['traffic'].get('hour',[]) or []:
        key=str(date(**item['date']))
        if key in result:
            result[key][item['time']['hour']]=[item['rx'],item['tx']]
    return result

class Handler(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def reply(self,status,body=b'',mime='application/json'):
        self.send_response(status)
        for k,v in [('Content-Type',mime),('Content-Length',str(len(body))),('Cache-Control','no-store'),('Referrer-Policy','no-referrer'),('X-Frame-Options','DENY'),('X-Content-Type-Options','nosniff'),('Content-Security-Policy',"default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'")]:
            self.send_header(k,v)
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        u=urlsplit(self.path)
        if not hmac.compare_digest(u.path.rstrip('/').encode(),prefix.encode()):
            return self.reply(404)
        if not u.query:return self.reply(200,page,'text/html; charset=utf-8')
        try:
            q=parse_qs(u.query)
            if self.command=='POST':
                if self.headers.get('X-Panel')!='save':return self.reply(403)
                n=int(q['keep'][0])
                if not 0<=n<=36500:raise ValueError()
                with lock:
                    configure(n)
                    daemon.send_signal(signal.SIGHUP)
                    cache.clear()
                return self.reply(200,b'{}')
            if 'hours' in q:
                first=datetime.strptime(q['start'][0],'%Y-%m-%d').date()
                last=datetime.strptime(q['end'][0],'%Y-%m-%d').date()
                key=(date.today(),'hours',first,last,keep())
                fetch=lambda:query_hours(first,last)
                ttl=20 if last==date.today() else 300
            else:
                day=datetime.strptime(q['day'][0],'%Y-%m-%d').date() if 'day' in q else None
                key=(date.today(),'daily',day,keep())
                fetch=lambda:query(day)
                ttl=20 if not day or day==date.today() else 300
            now=time.monotonic()
            with lock:
                hit=cache.get(key)
            if hit and now-hit[0]<ttl:
                body=hit[1]
            else:
                body=json.dumps(fetch()).encode()
                with lock:
                    if len(cache)>64:cache.clear()
                    cache[key]=(now,body)
            self.reply(200,body)
        except (KeyError,ValueError): self.reply(400)
        except Exception:
            logging.exception('vnStat query')
            self.reply(503)
    do_POST=do_GET

class Server(ThreadingMixIn,HTTPServer):
    daemon_threads=True
    def get_request(self):
        sock,addr=super().get_request()
        sock.settimeout(10)
        return sock,addr

if __name__=='__main__':
    if not cfg.exists(): configure(0)
    subprocess.run(['vnstatd','--config',str(cfg),'--initdb','--noadd'],check=True)
    try: names=run('--dbiflist','1').split()
    except RuntimeError: names=[]
    if nic not in names:run('--add','-i',nic)
    srv=Server(('0.0.0.0',int(os.environ['PORT'])),Handler)
    srv.timeout=1
    for sig in [signal.SIGTERM,signal.SIGINT]:signal.signal(sig,lambda *_:stop.set())
    daemon=subprocess.Popen(['vnstatd','--nodaemon','--config',str(cfg)])
    try:
        while not stop.is_set() and daemon.poll() is None:srv.handle_request()
        if not stop.is_set():raise RuntimeError('vnstatd exited')
    finally:
        srv.server_close()
        if daemon.poll() is None:
            daemon.terminate()
            daemon.wait(timeout=15)
