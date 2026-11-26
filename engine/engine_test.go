package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"testing"
	"time"
)

func startTest(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	port, err := Start(dir, "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(Stop)
	return "http://127.0.0.1:" + strconv.Itoa(port)
}

func TestHealthAndErrors(t *testing.T) {
	base := startTest(t)
	get := func(p string) (int, string) {
		r, err := http.Get(base + p)
		if err != nil {
			t.Fatal(err)
		}
		defer r.Body.Close()
		b, _ := io.ReadAll(r.Body)
		return r.StatusCode, string(b)
	}
	if c, b := get("/health"); c != 200 || b != "ok" {
		t.Fatalf("health %d %q", c, b)
	}
	if c, _ := get("/add?src=nonsense"); c != 400 {
		t.Fatalf("bad src gave %d", c)
	}
	if c, _ := get("/stream/0123456789abcdef0123456789abcdef01234567/0"); c != 404 {
		t.Fatalf("unknown torrent gave %d", c)
	}
	if c, _ := get("/stats/zz"); c != 400 {
		t.Fatalf("bad hash gave %d", c)
	}
}

// TestLiveSintel streams the start of Sintel (Blender Foundation, CC BY), WebTorrent's demo torrent.
// Needs the internet; runs only with MB_LIVE=1.
func TestLiveSintel(t *testing.T) {
	if os.Getenv("MB_LIVE") != "1" {
		t.Skip("set MB_LIVE=1")
	}
	base := startTest(t)
	const ih = "08ada5a7a6183aae1e09d831df6748d566095a10"
	q := url.Values{"src": {ih}, "wait": {"120"}, "tr": {"wss://tracker.webtorrent.dev", "udp://tracker.leechers-paradise.org:6969"}}
	start := time.Now()
	r, err := http.Get(base + "/add?" + q.Encode())
	if err != nil {
		t.Fatal(err)
	}
	var info struct {
		Name  string `json:"name"`
		Files []struct {
			I    int    `json:"i"`
			Path string `json:"path"`
			Size int64  `json:"size"`
		} `json:"files"`
	}
	json.NewDecoder(r.Body).Decode(&info)
	r.Body.Close()
	if r.StatusCode != 200 || len(info.Files) == 0 {
		t.Fatalf("add: %d %+v", r.StatusCode, info)
	}
	t.Logf("metadata in %s: %q, %d files", time.Since(start).Round(time.Millisecond), info.Name, len(info.Files))
	best := info.Files[0]
	for _, f := range info.Files {
		t.Logf("  %d %s %d", f.I, f.Path, f.Size)
		if f.Size > best.Size {
			best = f
		}
	}
	req, _ := http.NewRequest("GET", base+"/stream/"+ih+"/"+strconv.Itoa(best.I)+"/x.mp4", nil)
	req.Header.Set("Range", "bytes=1000000-1999999")
	start = time.Now()
	cl := &http.Client{Timeout: 3 * time.Minute}
	resp, err := cl.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	b, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || resp.StatusCode != 206 || len(b) != 1000000 {
		t.Fatalf("range read: status %d, %d bytes, err %v", resp.StatusCode, len(b), err)
	}
	t.Logf("1 MB from the middle of %s in %s (%s)", best.Path, time.Since(start).Round(time.Millisecond), resp.Header.Get("Content-Type"))
	sr, _ := http.Get(base + "/stats/" + ih + "?i=" + strconv.Itoa(best.I))
	sb, _ := io.ReadAll(sr.Body)
	sr.Body.Close()
	t.Logf("stats %s", sb)
	t.Log(eng.debugString())
}
