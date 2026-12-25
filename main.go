package main

import (
	"context"
	"crypto/subtle"
	"encoding/csv"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	_ "time/tzdata"
	// Embed the dashboard in the executable.
	_ "embed"
)

//go:embed index.html
var page []byte

type Volume [2]uint64
type Hours map[int]Volume
type History struct {
	mu   sync.RWMutex
	dir  string
	keep int
	rows map[string]Hours
}

var tehran *time.Location

func init() {
	var err error
	tehran, err = time.LoadLocation("Asia/Tehran")
	if err != nil {
		panic(err)
	}
}
func day(t time.Time) string { return t.In(tehran).Format("2006-01-02") }
func hourBoundary(t time.Time) time.Time {
	l := t.In(tehran)
	return time.Date(l.Year(), l.Month(), l.Day(), l.Hour(), 0, 0, 0, tehran).Add(time.Hour)
}
func atomic(path string, write func(*os.File) error) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".tmp-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if err = write(f); err != nil {
		f.Close()
		return err
	}
	if err = f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}
func openHistory(dir string) (*History, error) {
	h := &History{dir: dir, rows: map[string]Hours{}}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	if b, err := os.ReadFile(filepath.Join(dir, "retention")); err == nil {
		h.keep, err = strconv.Atoi(strings.TrimSpace(string(b)))
		if err != nil || h.keep < 0 || h.keep > 36500 {
			return nil, errors.New("invalid retention")
		}
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	files, err := filepath.Glob(filepath.Join(dir, "????-??.csv"))
	if err != nil {
		return nil, err
	}
	for _, p := range files {
		f, e := os.Open(p)
		if e != nil {
			return nil, e
		}
		rows, e := csv.NewReader(f).ReadAll()
		f.Close()
		if e != nil {
			return nil, e
		}
		for _, r := range rows {
			if len(r) != 4 {
				return nil, errors.New("invalid CSV")
			}
			d, e := time.Parse("2006-01-02", r[0])
			n, e2 := strconv.Atoi(r[1])
			rx, e3 := strconv.ParseUint(r[2], 10, 64)
			tx, e4 := strconv.ParseUint(r[3], 10, 64)
			if e != nil || e2 != nil || e3 != nil || e4 != nil || n < -1 || n > 23 || d.Format("2006-01") != filepath.Base(p)[:7] {
				return nil, errors.New("invalid history record")
			}
			if h.rows[r[0]] == nil {
				h.rows[r[0]] = Hours{}
			}
			h.rows[r[0]][n] = Volume{rx, tx}
		}
	}
	return h, nil
}
func (h *History) writeMonth(month string) error {
	p := filepath.Join(h.dir, month+".csv")
	var dates []string
	for d := range h.rows {
		if strings.HasPrefix(d, month) {
			dates = append(dates, d)
		}
	}
	if len(dates) == 0 {
		e := os.Remove(p)
		if os.IsNotExist(e) {
			return nil
		}
		return e
	}
	sort.Strings(dates)
	return atomic(p, func(f *os.File) error {
		w := csv.NewWriter(f)
		for _, d := range dates {
			for i := -1; i < 24; i++ {
				if v, ok := h.rows[d][i]; ok {
					if err := w.Write([]string{d, strconv.Itoa(i), strconv.FormatUint(v[0], 10), strconv.FormatUint(v[1], 10)}); err != nil {
						return err
					}
				}
			}
		}
		w.Flush()
		return w.Error()
	})
}
func (h *History) put(d string, n int, v Volume) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.rows[d] == nil {
		h.rows[d] = Hours{}
	}
	if _, ok := h.rows[d][n]; ok {
		return nil
	}
	h.rows[d][n] = v
	if e := h.writeMonth(d[:7]); e != nil {
		delete(h.rows[d], n)
		if len(h.rows[d]) == 0 {
			delete(h.rows, d)
		}
		return e
	}
	return nil
}
func (h *History) pruneLocked(now time.Time) error {
	if h.keep == 0 {
		return nil
	}
	cutoff := day(now.In(tehran).AddDate(0, 0, -h.keep))
	months := map[string]bool{}
	for d := range h.rows {
		if d < cutoff {
			months[d[:7]] = true
		}
	}
	for month := range months {
		old := map[string]Hours{}
		for d, v := range h.rows {
			if d < cutoff && strings.HasPrefix(d, month) {
				old[d] = v
				delete(h.rows, d)
			}
		}
		if e := h.writeMonth(month); e != nil {
			for d, v := range old {
				h.rows[d] = v
			}
			return e
		}
	}
	return nil
}
func (h *History) prune(now time.Time) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.pruneLocked(now)
}
func (h *History) retention(n int, now time.Time) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := atomic(filepath.Join(h.dir, "retention"), func(f *os.File) error { _, e := fmt.Fprintln(f, n); return e }); err != nil {
		return err
	}
	h.keep = n
	return h.pruneLocked(now)
}
func (h *History) daily() map[string]Volume {
	rows := make(map[string]Volume, len(h.rows))
	for d, hours := range h.rows {
		var v Volume
		for _, x := range hours {
			v[0] += x[0]
			v[1] += x[1]
		}
		rows[d] = v
	}
	return rows
}
func (h *History) hours(d string) Hours {
	r := Hours{}
	for n, v := range h.rows[d] {
		if n >= 0 {
			r[n] = v
		}
	}
	return r
}

type Snapshot struct {
	index string
	bytes Volume
}

func interfaceIndex(nic, path string) ([]byte, error) {
	if b, e := os.ReadFile(path); e == nil {
		return b, nil
	}
	i, e := net.InterfaceByName(nic)
	if e != nil {
		return nil, e
	}
	return []byte(strconv.Itoa(i.Index)), nil
}
func readCounters(nic string) (Snapshot, error) {
	idx := filepath.Join("/sys/class/net", nic, "ifindex")
	before, e := interfaceIndex(nic, idx)
	if e != nil {
		return Snapshot{}, e
	}
	data, e := os.ReadFile("/proc/net/dev")
	if e != nil {
		return Snapshot{}, e
	}
	for _, line := range strings.Split(string(data), "\n") {
		p := strings.LastIndex(line, ":")
		if p < 0 || strings.TrimSpace(line[:p]) != nic {
			continue
		}
		f := strings.Fields(line[p+1:])
		if len(f) < 16 {
			break
		}
		rx, e := strconv.ParseUint(f[0], 10, 64)
		if e != nil {
			return Snapshot{}, e
		}
		tx, e := strconv.ParseUint(f[8], 10, 64)
		if e != nil {
			return Snapshot{}, e
		}
		after, e := interfaceIndex(nic, idx)
		if e != nil {
			return Snapshot{}, e
		}
		if string(before) != string(after) {
			return Snapshot{}, errors.New("interface changed")
		}
		return Snapshot{string(before), Volume{rx, tx}}, nil
	}
	return Snapshot{}, errors.New("interface not found")
}
func delta(a, b Snapshot) (Volume, bool) {
	if a.index == "" || a.index != b.index || b.bytes[0] < a.bytes[0] || b.bytes[1] < a.bytes[1] {
		return Volume{}, false
	}
	return Volume{b.bytes[0] - a.bytes[0], b.bytes[1] - a.bytes[1]}, true
}

type Collector struct {
	h            *History
	read         func() (Snapshot, error)
	mu           sync.RWMutex
	active       bool
	old          Snapshot
	origin, next time.Time
}

func (c *Collector) setActive(v bool) { c.mu.Lock(); c.active = v; c.mu.Unlock() }
func (c *Collector) isActive() bool   { c.mu.RLock(); defer c.mu.RUnlock(); return c.active }
func (c *Collector) baseline(now time.Time) {
	c.origin, c.next = now, hourBoundary(now)
	v, e := c.read()
	if e != nil {
		log.Print(e)
		v = Snapshot{}
	}
	c.old = v
	c.setActive(e == nil)
}
func (c *Collector) tick(now time.Time) error {
	// Compare wall and monotonic elapsed times; on a clock jump, discard the
	// ambiguous interval rather than attributing several hours to one bucket.
	wall := time.Duration(now.UnixNano() - c.origin.UnixNano())
	elapsed := now.Sub(c.origin)
	if wall-elapsed > 5*time.Second || elapsed-wall > 5*time.Second || now.Before(c.origin) {
		c.baseline(now)
		return nil
	}
	if now.Before(c.next) {
		return nil
	}
	end := c.next
	v, e := c.read()
	if e != nil {
		log.Print(e)
		v = Snapshot{}
	}
	c.setActive(e == nil)
	diff, ok := delta(c.old, v)
	c.old, c.origin, c.next = v, now, hourBoundary(now)
	if e == nil && ok && now.Sub(end) <= 5*time.Second {
		t := end.Add(-time.Nanosecond).In(tehran)
		if e = c.h.put(day(t), t.Hour(), diff); e != nil {
			c.setActive(false)
			return e
		}
	}
	return c.h.prune(now)
}
func (c *Collector) loop(ctx context.Context) {
	c.baseline(time.Now())
	for {
		t := time.NewTimer(time.Until(c.next))
		select {
		case <-ctx.Done():
			t.Stop()
			return
		case <-t.C:
			if e := c.tick(time.Now()); e != nil {
				log.Print(e)
			}
		}
	}
}

type Dashboard struct {
	h   *History
	c   *Collector
	key string
}

func (d Dashboard) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'")
	if subtle.ConstantTimeCompare([]byte(strings.TrimRight(r.URL.Path, "/")), []byte("/"+d.key)) != 1 {
		http.NotFound(w, r)
		return
	}
	q := r.URL.Query()
	now := time.Now()
	var result interface{}
	switch r.Method {
	case http.MethodPost:
		if r.Header.Get("X-Panel") != "save" {
			http.Error(w, "Forbidden", 403)
			return
		}
		n, e := strconv.Atoi(q.Get("keep"))
		if e != nil || n < 0 || n > 36500 {
			http.Error(w, "Invalid retention", 400)
			return
		}
		if e = d.h.retention(n, now); e != nil {
			log.Print(e)
			http.Error(w, "Storage failure", 503)
			return
		}
		result = map[string]interface{}{}
	case http.MethodGet:
		if len(q) == 0 {
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			w.Write(page)
			return
		}
		d.h.mu.RLock()
		if key := q.Get("day"); key != "" {
			_, e := time.Parse("2006-01-02", key)
			if e != nil || key > day(now) {
				d.h.mu.RUnlock()
				http.Error(w, "Invalid date", 400)
				return
			}
			result = map[string]interface{}{"rows": d.h.hours(key)}
		} else if q.Has("hours") {
			first, e := time.Parse("2006-01-02", q.Get("start"))
			last, e2 := time.Parse("2006-01-02", q.Get("end"))
			if e != nil || e2 != nil || last.Before(first) || last.Sub(first) > 7*24*time.Hour || q.Get("end") > day(now) {
				d.h.mu.RUnlock()
				http.Error(w, "Invalid range", 400)
				return
			}
			rows := map[string]Hours{}
			for t := first; !t.After(last); t = t.AddDate(0, 0, 1) {
				k := t.Format("2006-01-02")
				rows[k] = d.h.hours(k)
			}
			result = rows
		} else {
			result = map[string]interface{}{"rows": d.h.daily(), "keep": d.h.keep, "today": day(now), "active": d.c.isActive()}
		}
		d.h.mu.RUnlock()
	default:
		w.WriteHeader(405)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(result)
}
func main() {
	root := os.Getenv("STATE_DIRECTORY")
	if root == "" {
		root = "/var/lib/traffic-monitor-web"
	}
	nic, key, port := os.Getenv("NIC"), os.Getenv("KEY"), os.Getenv("PORT")
	if nic == "" || key == "" || port == "" {
		log.Fatal("Missing NIC, KEY or PORT")
	}
	h, e := openHistory(filepath.Join(root, "history"))
	if e != nil {
		log.Fatal(e)
	}
	if e = h.prune(time.Now()); e != nil {
		log.Fatal(e)
	}
	c := &Collector{h: h, read: func() (Snapshot, error) { return readCounters(nic) }}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer cancel()
	go c.loop(ctx)
	srv := &http.Server{Addr: ":" + port, Handler: Dashboard{h, c, key}, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 10 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 8192}
	go func() {
		<-ctx.Done()
		sctx, done := context.WithTimeout(context.Background(), 3*time.Second)
		defer done()
		srv.Shutdown(sctx)
	}()
	if e = srv.ListenAndServe(); e != nil && e != http.ErrServerClosed {
		log.Fatal(e)
	}
}
