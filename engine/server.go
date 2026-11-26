// MyBox torrent engine: a small HTTP server on 127.0.0.1 that adds torrents with anacrolix/torrent and serves
// their files with Range support, so VLC can play a torrent like any web video.
//
// Endpoints (all GET, JSON unless noted):
//
//	/health                          "ok" (text)
//	/add?src=<magnet|infohash>&tr=…  adds the torrent, waits up to `wait` seconds (default 45) for its info,
//	                                 answers {ih,name,files:[{i,path,size,done}]}
//	/stream/<ih>/<idx>[/<name>]      the file's bytes (Range); pieces are fetched around the read position
//	/stats/<ih>?i=<idx>              {peers,seeds,speed,done,size}: speed in bytes/s since the last call
//	/download/<ih>/<idx>             fetch the whole file (for Downloads); keeps the torrent from being reaped
//	/file/<ih>/<idx>                 {path,size,done}: where the file is on disk and how much of it is there
//	/release/<ih>                    the player let go of it; it is dropped (and its data deleted) when idle
//	/drop/<ih>?purge=1               drop it now; purge=1 also deletes its data
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
)

// Public trackers added to every torrent, on top of the ones the add-on sent.
var defaultTrackers = []string{
	"udp://tracker.opentrackr.org:1337/announce",
	"udp://open.stealth.si:80/announce",
	"udp://tracker.torrent.eu.org:451/announce",
	"udp://exodus.desync.com:6969/announce",
	"udp://open.demonii.com:1337/announce",
	"udp://tracker.openbittorrent.com:6969/announce",
	"udp://explodie.org:6969/announce",
	"udp://tracker.dler.org:6969/announce",
	"udp://tracker.tiny-vps.com:6969/announce",
	"https://tracker.tamersunion.org:443/announce",
}

const idleDrop = 2 * time.Minute

type tstate struct {
	streams     int       // open /stream requests
	lastUse     time.Time // last request that touched it
	held        bool      // a player has it open (between /add and /release)
	downloading bool      // /download asked for the whole file
	lastBytes   int64
	lastAt      time.Time
}

type Engine struct {
	cl    *torrent.Client
	dir   string
	port  int
	srv   *http.Server
	mu    sync.Mutex
	state map[metainfo.Hash]*tstate
	quit  chan struct{}
}

var (
	engMu sync.Mutex
	eng   *Engine
)

// Start starts the engine once and returns its port; later calls return the same port.
func Start(dir, addr string) (int, error) {
	engMu.Lock()
	defer engMu.Unlock()
	if eng != nil {
		return eng.port, nil
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return 0, err
	}
	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = dir
	cfg.Seed = false
	cfg.NoDefaultPortForwarding = true
	cfg.ListenPort = 0
	pc, err := storage.NewDefaultPieceCompletionForDir(dir)
	if err != nil {
		pc = storage.NewMapPieceCompletion()
	}
	cfg.DefaultStorage = storage.NewFileOpts(storage.NewFileClientOpts{
		ClientBaseDir: dir,
		// <dir>/<infohash>/<path in the torrent>, so the app can find and clean files by info hash.
		TorrentDirMaker: func(baseDir string, info *metainfo.Info, ih metainfo.Hash) string {
			return filepath.Join(baseDir, ih.HexString())
		},
		FilePathMaker: func(opts storage.FilePathMakerOpts) string {
			return filepath.Join(filePathParts(opts.Info, opts.File)...)
		},
		PieceCompletion: pc,
	})
	cl, err := torrent.NewClient(cfg)
	if err != nil {
		return 0, err
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		cl.Close()
		return 0, err
	}
	e := &Engine{cl: cl, dir: dir, port: ln.Addr().(*net.TCPAddr).Port, state: map[metainfo.Hash]*tstate{}, quit: make(chan struct{})}
	e.srv = &http.Server{Handler: e.routes(), ReadHeaderTimeout: 20 * time.Second}
	go e.srv.Serve(ln)
	go e.reaper()
	eng = e
	return e.port, nil
}

// Stop closes the server and the client (used by tests).
func Stop() {
	engMu.Lock()
	defer engMu.Unlock()
	if eng == nil {
		return
	}
	close(eng.quit)
	eng.srv.Close()
	eng.cl.Close()
	eng = nil
}

func filePathParts(info *metainfo.Info, f *metainfo.FileInfo) []string {
	var parts []string
	if f != nil {
		parts = f.BestPath()
	}
	if len(parts) == 0 && info != nil {
		parts = []string{info.BestName()}
	}
	clean := make([]string, 0, len(parts))
	for _, p := range parts {
		p = strings.ReplaceAll(p, "/", "_")
		if p == "" || p == "." || p == ".." {
			p = "_"
		}
		clean = append(clean, p)
	}
	if len(clean) == 0 {
		clean = []string{"file"}
	}
	return clean
}

func (e *Engine) routes() http.Handler {
	m := http.NewServeMux()
	m.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "ok") })
	m.HandleFunc("/add", e.handleAdd)
	m.HandleFunc("/stream/", e.handleStream)
	m.HandleFunc("/stats/", e.handleStats)
	m.HandleFunc("/download/", e.handleDownload)
	m.HandleFunc("/file/", e.handleFile)
	m.HandleFunc("/release/", e.handleRelease)
	m.HandleFunc("/drop/", e.handleDrop)
	return m
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func fail(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

func (e *Engine) st(h metainfo.Hash) *tstate {
	s := e.state[h]
	if s == nil {
		s = &tstate{}
		e.state[h] = s
	}
	s.lastUse = time.Now()
	return s
}

func parseHash(s string) (metainfo.Hash, error) {
	s = strings.ToLower(strings.TrimSpace(s))
	if len(s) != 40 {
		return metainfo.Hash{}, errors.New("bad info hash")
	}
	var h metainfo.Hash
	if err := h.FromHexString(s); err != nil {
		return metainfo.Hash{}, err
	}
	return h, nil
}

// pathArgs splits "/stream/<ih>/<idx>/..." into the hash and the index (-1 when absent).
func pathArgs(p, prefix string) (metainfo.Hash, int, error) {
	rest := strings.Trim(strings.TrimPrefix(p, prefix), "/")
	parts := strings.Split(rest, "/")
	h, err := parseHash(parts[0])
	if err != nil {
		return h, -1, err
	}
	idx := -1
	if len(parts) > 1 && parts[1] != "" {
		if idx, err = strconv.Atoi(parts[1]); err != nil {
			return h, -1, errors.New("bad file index")
		}
	}
	return h, idx, nil
}

type fileJSON struct {
	I    int    `json:"i"`
	Path string `json:"path"`
	Size int64  `json:"size"`
	Done int64  `json:"done"`
}

func (e *Engine) torrentJSON(t *torrent.Torrent) map[string]any {
	files := []fileJSON{}
	for i, f := range t.Files() {
		files = append(files, fileJSON{I: i, Path: f.DisplayPath(), Size: f.Length(), Done: f.BytesCompleted()})
	}
	return map[string]any{"ih": t.InfoHash().HexString(), "name": t.Name(), "files": files}
}

func (e *Engine) handleAdd(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	src := strings.TrimSpace(q.Get("src"))
	var t *torrent.Torrent
	var err error
	if strings.HasPrefix(strings.ToLower(src), "magnet:") {
		t, err = e.cl.AddMagnet(src)
	} else {
		var h metainfo.Hash
		if h, err = parseHash(src); err == nil {
			t, _ = e.cl.AddTorrentInfoHash(h)
		}
	}
	if err != nil {
		fail(w, http.StatusBadRequest, "Invalid link: "+err.Error())
		return
	}
	trs := append([]string{}, q["tr"]...)
	trs = append(trs, defaultTrackers...)
	tiers := make([][]string, 0, len(trs))
	for _, tr := range trs {
		if tr = strings.TrimSpace(tr); tr != "" {
			tiers = append(tiers, []string{tr})
		}
	}
	t.AddTrackers(tiers)
	e.mu.Lock()
	s := e.st(t.InfoHash())
	if q.Get("hold") != "0" {
		s.held = true
	}
	e.mu.Unlock()

	wait := 45 * time.Second
	if v, err := strconv.Atoi(q.Get("wait")); err == nil && v > 0 && v <= 300 {
		wait = time.Duration(v) * time.Second
	}
	select {
	case <-t.GotInfo():
	case <-time.After(wait):
		fail(w, http.StatusGatewayTimeout, "Timed out fetching torrent metadata.")
		return
	case <-r.Context().Done():
		return
	}
	writeJSON(w, http.StatusOK, e.torrentJSON(t))
}

func (e *Engine) lookup(w http.ResponseWriter, h metainfo.Hash, idx int, needFile bool) (*torrent.Torrent, *torrent.File, bool) {
	t, ok := e.cl.Torrent(h)
	if !ok {
		fail(w, http.StatusNotFound, "unknown torrent")
		return nil, nil, false
	}
	if t.Info() == nil {
		if needFile {
			fail(w, http.StatusServiceUnavailable, "no metadata yet")
			return nil, nil, false
		}
		return t, nil, true
	}
	if !needFile && idx < 0 {
		return t, nil, true
	}
	files := t.Files()
	if idx < 0 || idx >= len(files) {
		fail(w, http.StatusNotFound, "no such file")
		return nil, nil, false
	}
	return t, files[idx], true
}

func contentType(name string) string {
	ext := strings.ToLower(path.Ext(name))
	switch ext {
	case ".mkv":
		return "video/x-matroska"
	case ".mp4", ".m4v":
		return "video/mp4"
	case ".avi":
		return "video/x-msvideo"
	case ".webm":
		return "video/webm"
	case ".ts":
		return "video/mp2t"
	}
	if t := mime.TypeByExtension(ext); t != "" {
		return t
	}
	return "application/octet-stream"
}

func (e *Engine) handleStream(w http.ResponseWriter, r *http.Request) {
	h, idx, err := pathArgs(r.URL.Path, "/stream/")
	if err != nil {
		fail(w, http.StatusBadRequest, err.Error())
		return
	}
	_, f, ok := e.lookup(w, h, idx, true)
	if !ok {
		return
	}
	e.mu.Lock()
	e.st(h).streams++
	e.mu.Unlock()
	defer func() {
		e.mu.Lock()
		s := e.st(h)
		s.streams--
		e.mu.Unlock()
	}()

	rd := f.NewReader()
	var once sync.Once
	closeRd := func() { once.Do(func() { rd.Close() }) }
	defer closeRd()
	rd.SetResponsive()
	ra := f.Length() / 50
	if ra < 8<<20 {
		ra = 8 << 20
	}
	if ra > 48<<20 {
		ra = 48 << 20
	}
	rd.SetReadahead(ra)
	// A blocked Read ends when VLC hangs up (it does on every seek).
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-r.Context().Done():
			closeRd()
		case <-done:
		}
	}()
	w.Header().Set("Content-Type", contentType(f.DisplayPath()))
	w.Header().Set("Accept-Ranges", "bytes")
	http.ServeContent(w, r, path.Base(f.DisplayPath()), time.Time{}, rd)
}

func (e *Engine) handleStats(w http.ResponseWriter, r *http.Request) {
	h, _, err := pathArgs(r.URL.Path, "/stats/")
	if err != nil {
		fail(w, http.StatusBadRequest, err.Error())
		return
	}
	t, _, ok := e.lookup(w, h, -1, false)
	if !ok {
		return
	}
	st := t.Stats()
	read := st.BytesReadUsefulData.Int64()
	now := time.Now()
	e.mu.Lock()
	s := e.st(h)
	var speed int64
	if !s.lastAt.IsZero() {
		if dt := now.Sub(s.lastAt).Seconds(); dt > 0.2 {
			speed = int64(float64(read-s.lastBytes) / dt)
		}
	}
	s.lastBytes, s.lastAt = read, now
	e.mu.Unlock()
	out := map[string]any{"peers": st.ActivePeers, "seeds": st.ConnectedSeeders, "total": st.TotalPeers, "speed": speed, "hasInfo": t.Info() != nil}
	if idx, err := strconv.Atoi(r.URL.Query().Get("i")); err == nil && t.Info() != nil {
		if files := t.Files(); idx >= 0 && idx < len(files) {
			out["done"] = files[idx].BytesCompleted()
			out["size"] = files[idx].Length()
		}
	}
	writeJSON(w, http.StatusOK, out)
}

func (e *Engine) filePath(t *torrent.Torrent, f *torrent.File) string {
	fi := f.FileInfo()
	parts := append([]string{e.dir, t.InfoHash().HexString()}, filePathParts(t.Info(), &fi)...)
	return filepath.Join(parts...)
}

func (e *Engine) handleDownload(w http.ResponseWriter, r *http.Request) {
	h, idx, err := pathArgs(r.URL.Path, "/download/")
	if err != nil {
		fail(w, http.StatusBadRequest, err.Error())
		return
	}
	t, f, ok := e.lookup(w, h, idx, true)
	if !ok {
		return
	}
	e.mu.Lock()
	e.st(h).downloading = true
	e.mu.Unlock()
	f.Download()
	writeJSON(w, http.StatusOK, map[string]any{"path": e.filePath(t, f), "size": f.Length(), "done": f.BytesCompleted()})
}

func (e *Engine) handleFile(w http.ResponseWriter, r *http.Request) {
	h, idx, err := pathArgs(r.URL.Path, "/file/")
	if err != nil {
		fail(w, http.StatusBadRequest, err.Error())
		return
	}
	t, f, ok := e.lookup(w, h, idx, true)
	if !ok {
		return
	}
	e.mu.Lock()
	e.st(h)
	e.mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{"path": e.filePath(t, f), "size": f.Length(), "done": f.BytesCompleted()})
}

func (e *Engine) handleRelease(w http.ResponseWriter, r *http.Request) {
	h, _, err := pathArgs(r.URL.Path, "/release/")
	if err != nil {
		fail(w, http.StatusBadRequest, err.Error())
		return
	}
	e.mu.Lock()
	e.st(h).held = false
	e.mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (e *Engine) drop(h metainfo.Hash, purge bool) {
	if t, ok := e.cl.Torrent(h); ok {
		t.Drop()
	}
	e.mu.Lock()
	delete(e.state, h)
	e.mu.Unlock()
	if purge {
		os.RemoveAll(filepath.Join(e.dir, h.HexString()))
	}
}

func (e *Engine) handleDrop(w http.ResponseWriter, r *http.Request) {
	h, _, err := pathArgs(r.URL.Path, "/drop/")
	if err != nil {
		fail(w, http.StatusBadRequest, err.Error())
		return
	}
	e.drop(h, r.URL.Query().Get("purge") == "1")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// reaper drops torrents nobody has used for a while and deletes what they cached.
func (e *Engine) reaper() {
	tick := time.NewTicker(30 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-e.quit:
			return
		case <-tick.C:
		}
		var idle []metainfo.Hash
		e.mu.Lock()
		for h, s := range e.state {
			if s.streams == 0 && !s.held && !s.downloading && time.Since(s.lastUse) > idleDrop {
				idle = append(idle, h)
			}
		}
		e.mu.Unlock()
		for _, h := range idle {
			e.drop(h, true)
		}
	}
}

// debugString lists the torrents (for tests).
func (e *Engine) debugString() string {
	var out []string
	for _, t := range e.cl.Torrents() {
		out = append(out, fmt.Sprintf("%s %q", t.InfoHash().HexString(), t.Name()))
	}
	sort.Strings(out)
	return strings.Join(out, "\n")
}
