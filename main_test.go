package main

import (
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func at(s string) time.Time {
	t, e := time.ParseInLocation("2006-01-02 15:04:05", s, tehran)
	if e != nil {
		panic(e)
	}
	return t
}
func TestHourlyBaselineAndMidnight(t *testing.T) {
	h, e := openHistory(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	s := Snapshot{"9", Volume{700_000_000_000, 20_000_000_000}}
	c := Collector{h: h, read: func() (Snapshot, error) { return s, nil }}
	c.baseline(at("2026-12-25 23:30:00"))
	if len(h.rows) != 0 {
		t.Fatal("baseline counted")
	}
	s.bytes[0] += 1000
	s.bytes[1] += 500
	if e = c.tick(at("2026-12-26 00:00:00")); e != nil {
		t.Fatal(e)
	}
	if v := h.rows["2026-12-25"][23]; v != (Volume{1000, 500}) {
		t.Fatalf("wrong volume %v", v)
	}
	s.bytes = Volume{10, 20}
	c.tick(at("2026-12-26 01:00:00"))
	if len(h.rows) != 1 {
		t.Fatal("counter reset counted")
	}
	s.bytes = Volume{60, 70}
	c.tick(at("2026-12-26 02:00:00"))
	if v := h.rows["2026-12-26"][1]; v != (Volume{50, 50}) {
		t.Fatal(v)
	}
	s.bytes = Volume{160, 170}
	c.tick(at("2026-12-26 04:00:00"))
	if len(h.rows["2026-12-26"]) != 1 {
		t.Fatal("missed hours counted")
	}
	again, e := openHistory(h.dir)
	if e != nil {
		t.Fatal(e)
	}
	if again.rows["2026-12-25"][23] != (Volume{1000, 500}) {
		t.Fatal("persistence")
	}
}
func TestRetentionAndAPI(t *testing.T) {
	h, e := openHistory(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	for _, d := range []string{"2026-11-30", "2026-12-20", "2026-12-24", "2026-12-25"} {
		if e = h.put(d, 0, Volume{5, 6}); e != nil {
			t.Fatal(e)
		}
	}
	if e = h.retention(5, at("2026-12-25 12:00:00")); e != nil {
		t.Fatal(e)
	}
	if _, e = os.Stat(filepath.Join(h.dir, "2026-11.csv")); !os.IsNotExist(e) {
		t.Fatal("expired file still exists")
	}
	if len(h.rows) != 3 {
		t.Fatal(h.rows)
	}
	d := Dashboard{h: h, c: &Collector{}, key: "secret"}
	w := httptest.NewRecorder()
	d.ServeHTTP(w, httptest.NewRequest("GET", "/secret?daily=1", nil))
	var out struct {
		Rows map[string]Volume
		Keep int
	}
	if e = json.Unmarshal(w.Body.Bytes(), &out); e != nil || len(out.Rows) != 3 || out.Keep != 5 {
		t.Fatal(w.Body.String())
	}
	w = httptest.NewRecorder()
	d.ServeHTTP(w, httptest.NewRequest("GET", "/bad?daily=1", nil))
	if w.Code != 404 {
		t.Fatal(w.Code)
	}
	w = httptest.NewRecorder()
	d.ServeHTTP(w, httptest.NewRequest("POST", "/secret?keep=0", nil))
	if w.Code != 403 {
		t.Fatal(w.Code)
	}
}
