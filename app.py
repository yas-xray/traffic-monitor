import os, json, subprocess, signal, ssl, threading, time, hmac, logging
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
            with lock:
                if self.command=='POST':
                    if self.headers.get('X-Panel')!='save':return self.reply(403)
                    n=int(q['keep'][0])
                    if not 0<=n<=36500:raise ValueError()
                    configure(n)
                    daemon.send_signal(signal.SIGHUP)
                    cache.clear()
                    return self.reply(200,b'{}')
                day=datetime.strptime(q['day'][0],'%Y-%m-%d').date() if 'day' in q else None
                now=time.monotonic()
                k=(date.today(),day)
                if k not in cache or now-cache[k][0]>20:
                    if len(cache)>32:cache.clear()
                    cache[k]=(now,json.dumps(query(day)).encode())
                body=cache[k][1]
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
        return context.wrap_socket(sock,server_side=True,do_handshake_on_connect=False),addr

if __name__=='__main__':
    if not cfg.exists(): configure(0)
    subprocess.run(['vnstatd','--config',str(cfg),'--initdb','--noadd'],check=True)
    try: names=run('--dbiflist','1').split()
    except RuntimeError: names=[]
    if nic not in names:run('--add','-i',nic)
    context=ssl.SSLContext(getattr(ssl,"PROTOCOL_TLS_SERVER",ssl.PROTOCOL_TLSv1_2))
    if hasattr(ssl,"TLSVersion"):context.minimum_version=ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(os.environ.get('CERT','/etc/traffic-monitor-web/server.crt'),os.environ.get('CERT_KEY','/etc/traffic-monitor-web/server.key'))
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
