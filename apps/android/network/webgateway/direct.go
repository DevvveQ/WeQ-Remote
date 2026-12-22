package webgateway

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const directPath = "/_weq-remote-local/direct"
const directType = "application/x-weq-direct+json"
const directVersion = "2"
const directLimit = 4 << 30
const c2cFileHost = "grouptalk.c2c.qq.com"
const c2cFilePath = "/qqdownloadftnv5"

var filePath = regexp.MustCompile("^/ftn_handler/[a-fA-F0-9]+/$")
var flashPicPath = regexp.MustCompile("^/offpic_new//\\d+-\\d+-[0-9A-Fa-f]{32}/(?:0|198|720)$")
var byteRange = regexp.MustCompile("^bytes=([0-9]+)-([0-9]*)$")
var contentRange = regexp.MustCompile("^bytes ([0-9]+)-([0-9]+)/([0-9]+)$")
var silkMagic = []byte("#!SILK_V3")
var invalidDirect = errors.New("direct media unavailable")

type directSource struct {
	URL  string `json:"url"`
	Kind string `json:"kind"`
	Name string `json:"name"`
	Size int64  `json:"size"`
}

func (s directSource) limit() int64 {
	if s.Kind == "image" || s.Kind == "voice" {
		return 64 << 20
	}
	return directLimit
}

func albumHostAllowed(host, kind string) bool {
	if kind == "video" {
		return strings.HasSuffix(host, ".photo.qq.com") || strings.HasSuffix(host, ".video.qq.com")
	}
	if kind != "image" {
		return false
	}
	return host == "imgcache.qq.com" ||
		host == "p.qpic.cn" ||
		strings.HasSuffix(host, ".qpic.cn") ||
		host == "photo.store.qq.com" ||
		strings.HasSuffix(host, ".photo.store.qq.com") ||
		strings.HasSuffix(host, ".gtimg.com") ||
		strings.HasSuffix(host, ".qzone.qq.com") ||
		strings.HasSuffix(host, ".myqcloud.com")
}

func singleValueQuery(raw string) (url.Values, bool) {
	if raw == "" {
		return nil, false
	}
	q, err := url.ParseQuery(raw)
	if err != nil {
		return nil, false
	}
	for _, values := range q {
		if len(values) != 1 {
			return nil, false
		}
	}
	return q, true
}

func isSilkHeader(sample []byte) bool {
	if bytes.HasPrefix(sample, silkMagic) {
		return true
	}
	return len(sample) >= 1+len(silkMagic) && bytes.Equal(sample[1:1+len(silkMagic)], silkMagic)
}

func (s directSource) allowed() bool {
	u, err := url.Parse(s.URL)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Host != u.Hostname() || u.Fragment != "" || (u.RawPath != "" && u.RawPath != u.Path) || s.Size < 0 || s.Size > s.limit() {
		return false
	}
	host := strings.ToLower(u.Host)
	if (s.Kind == "file" || s.Kind == "flash") && (host == "ftn.qq.com" || strings.HasSuffix(host, ".ftn.qq.com")) && filePath.MatchString(u.Path) {
		return true
	}
	if s.Kind == "file" && host == c2cFileHost && u.Path == c2cFilePath {
		q, ok := singleValueQuery(u.RawQuery)
		return ok && q.Get("rkey") != "" && q.Get("isthumb") == "0"
	}
	if s.Kind == "image" && host == "c2cpicdw.qpic.cn" && strings.HasPrefix(u.Path, "/offpic_new/") {
		return u.RawQuery == "" && flashPicPath.MatchString(u.Path)
	}
	if u.Path == "/download" && (host == "multimedia.nt.qq.com.cn" || (s.Kind == "flash" && host == "multimedia.qfile.qq.com")) {
		if s.Kind == "flash" {
			return u.RawQuery != ""
		}
		if s.Kind != "image" && s.Kind != "video" && s.Kind != "voice" {
			return false
		}
		q, ok := singleValueQuery(u.RawQuery)
		return ok && q.Get("fileid") != "" && q.Get("rkey") != ""
	}
	if s.Kind == "image" || s.Kind == "video" {
		return albumHostAllowed(host, s.Kind)
	}
	return false
}

// Separate transport: never inherit the desktop tunnel, authorization or WebView cookies.
type idleConn struct{ net.Conn }

func (c idleConn) Read(b []byte) (int, error) {
	if err := c.SetReadDeadline(time.Now().Add(30 * time.Second)); err != nil {
		return 0, err
	}
	return c.Conn.Read(b)
}

var qqTransport = &http.Transport{
	DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
		c, err := (&net.Dialer{Timeout: 10 * time.Second}).DialContext(ctx, network, addr)
		if err != nil {
			return nil, err
		}
		return idleConn{c}, nil
	},
	TLSHandshakeTimeout: 10 * time.Second, ResponseHeaderTimeout: 15 * time.Second,
	IdleConnTimeout: 30 * time.Second, MaxConnsPerHost: 4, DisableCompression: true,
}

func (s directSource) fetch(ctx context.Context, requested string, net http.RoundTripper) (*http.Response, error) {
	if !s.allowed() || (requested != "" && (s.Kind != "video" || !byteRange.MatchString(requested))) {
		return nil, invalidDirect
	}
	req, err := http.NewRequestWithContext(ctx, "GET", s.URL, nil)
	if err != nil {
		return nil, invalidDirect
	}
	if requested != "" {
		req.Header.Set("Range", requested)
	}
	res, err := net.RoundTrip(req)
	if err != nil {
		return nil, invalidDirect
	}
	typ := strings.ToLower(strings.TrimSpace(strings.Split(res.Header.Get("Content-Type"), ";")[0]))
	length := res.ContentLength
	ok := length > 0 && length <= s.limit() && res.Header.Get("Content-Encoding") == "" && !strings.HasPrefix(typ, "text/") && typ != "application/json" && typ != "application/xhtml+xml"
	if requested == "" {
		ok = ok && res.StatusCode == 200 && (s.Size == 0 || length == s.Size)
	} else {
		bounds := contentRange.FindStringSubmatch(res.Header.Get("Content-Range"))
		want := byteRange.FindStringSubmatch(requested)
		if res.StatusCode != 206 || bounds == nil {
			ok = false
		} else {
			first, _ := strconv.ParseInt(bounds[1], 10, 64)
			last, _ := strconv.ParseInt(bounds[2], 10, 64)
			total, _ := strconv.ParseInt(bounds[3], 10, 64)
			end := total - 1
			if want[2] != "" {
				n, _ := strconv.ParseInt(want[2], 10, 64)
				end = min(end, n)
			}
			ok = ok && bounds[1] == want[1] && last == end && first <= last && total <= s.limit() && last-first+1 == length && (s.Size == 0 || total == s.Size)
		}
	}
	reader := bufio.NewReader(io.LimitReader(res.Body, length))
	if ok {
		sample, readErr := reader.Peek(int(min(length, 512)))
		ok = readErr == nil
		detected := http.DetectContentType(sample)
		if requested == "" && strings.HasPrefix(detected, "text/html") {
			ok = false
		}
		switch s.Kind {
		case "image":
			ok = ok && strings.HasPrefix(detected, "image/")
			typ = detected
		case "video":
			if requested == "" || (strings.HasPrefix(requested, "bytes=0-") && len(sample) >= 12) {
				ok = ok && len(sample) >= 12 && bytes.Equal(sample[4:8], []byte("ftyp"))
			}
			typ = "video/mp4"
		case "voice":
			// QQ NTV2 语音响应常把 SILK 正文标成 audio/mp3，以文件头（含单字节标志位）为准。
			ok = ok && isSilkHeader(sample)
			typ = "application/octet-stream"
		}
	}
	if !ok {
		res.Body.Close()
		return nil, invalidDirect
	}
	if s.Kind == "video" {
		typ = "video/mp4"
	} else if s.Kind == "voice" {
		typ = "application/octet-stream"
	}
	headers := make(http.Header)
	headers.Set("Content-Type", typ)
	headers.Set("Content-Length", strconv.FormatInt(length, 10))
	headers.Set("Cache-Control", "private, no-store")
	headers.Set("X-Content-Type-Options", "nosniff")
	if s.Kind == "video" {
		headers.Set("Accept-Ranges", "bytes")
	}
	if requested != "" {
		headers.Set("Content-Range", res.Header.Get("Content-Range"))
	}
	res.Header = headers
	res.Body = struct {
		io.Reader
		io.Closer
	}{reader, res.Body}
	return res, nil
}

type directTransport struct{ base, cdn http.RoundTripper }

func directKindAllowed(req *http.Request, kind string) bool {
	switch req.URL.Path {
	case "/_media/pic", "/_media/flashpic":
		return kind == "image"
	case "/_media/video", "/_media/album":
		return kind == "image" || kind == "video"
	case "/_media/ptt":
		return req.URL.Query().Get("format") == "raw" && kind == "voice"
	default:
		return false
	}
}

func directEligibleRequest(req *http.Request) bool {
	if req.Method != "GET" {
		return false
	}
	switch req.URL.Path {
	case "/_media/pic", "/_media/video", "/_media/flashpic", "/_media/album":
		return true
	case "/_media/ptt":
		return req.URL.Query().Get("format") == "raw"
	default:
		return false
	}
}

func (t directTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if !directEligibleRequest(req) {
		return t.base.RoundTrip(req)
	}
	probe := req.Clone(req.Context())
	probe.Header.Set("X-WeQ-Direct", "1")
	probe.Header.Set("Accept-Encoding", "identity")
	res, err := t.base.RoundTrip(probe)
	if err != nil || res.StatusCode != 200 || strings.Split(res.Header.Get("Content-Type"), ";")[0] != directType {
		return res, err
	}
	var src directSource
	err = json.NewDecoder(io.LimitReader(res.Body, 16384)).Decode(&src)
	res.Body.Close()
	if err == nil && directKindAllowed(req, src.Kind) {
		if media, e := src.fetch(req.Context(), req.Header.Get("Range"), t.cdn); e == nil {
			media.Request = req
			if scope := res.Header.Get("X-WeQ-Cache-Scope"); scope != "" && req.URL.Path != "/_media/flashpic" {
				media.Header.Set("X-WeQ-Cache-Scope", scope)
				media.Header.Set("Cache-Control", "private, no-cache")
			}
			return media, nil
		}
	}
	if req.Context().Err() != nil {
		return nil, req.Context().Err()
	}
	fallback := req.Clone(req.Context())
	fallback.Header.Del("X-WeQ-Direct")
	return t.base.RoundTrip(fallback)
}

type directFile struct {
	file  *os.File
	name  string
	timer *time.Timer
}

func (g *Gateway) serveDirect(w http.ResponseWriter, r *http.Request, cdn http.RoundTripper) {
	w.Header().Set("Cache-Control", "no-store")
	if r.URL.Path != directPath {
		id := strings.TrimPrefix(r.URL.Path, directPath+"/")
		g.mu.Lock()
		f := g.directFiles[id]
		if f != nil && (r.Method == "GET" || r.Method == "DELETE") {
			delete(g.directFiles, id)
			f.timer.Stop()
		}
		g.mu.Unlock()
		if f != nil && r.Method == "DELETE" {
			f.file.Close()
			w.WriteHeader(204)
			return
		}
		if f == nil || r.Method != "GET" {
			http.NotFound(w, r)
			return
		}
		defer f.file.Close()
		w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": f.name}))
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		http.ServeContent(w, r, f.name, time.Time{}, f.file)
		return
	}
	if r.Method == "HEAD" {
		w.Header().Set("X-WeQ-Direct", "1")
		w.Header().Set("X-WeQ-Direct-Version", directVersion)
		w.WriteHeader(204)
		return
	}
	var src directSource
	if r.Method != "POST" || r.Header.Get("Content-Type") != "application/json" || r.Header.Get("Origin") != g.origin || json.NewDecoder(http.MaxBytesReader(w, r.Body, 16384)).Decode(&src) != nil || !src.allowed() {
		w.WriteHeader(400)
		return
	}
	g.mu.Lock()
	route := g.routeDone
	if route == nil || g.directActive+len(g.directFiles) >= 3 {
		g.mu.Unlock()
		w.WriteHeader(503)
		return
	}
	g.directActive++
	g.mu.Unlock()
	defer func() { g.mu.Lock(); g.directActive--; g.mu.Unlock() }()
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Minute)
	defer cancel()
	res, err := src.fetch(ctx, "", cdn)
	if err != nil {
		w.WriteHeader(502)
		return
	}
	defer res.Body.Close()
	webStorage.Lock()
	dir := webStorage.directory
	webStorage.Unlock()
	file, err := os.CreateTemp(dir, ".direct-")
	if err != nil {
		w.WriteHeader(507)
		return
	}
	// Both platforms keep the open descriptor valid after unlink, including during system save.
	if os.Remove(file.Name()) != nil {
		file.Close()
		w.WriteHeader(507)
		return
	}
	n, err := io.Copy(file, res.Body)
	if err != nil || n != res.ContentLength || ctx.Err() != nil {
		file.Close()
		w.WriteHeader(502)
		return
	}
	name := path.Base(strings.ReplaceAll(src.Name, "\\", "/"))
	if name == "." || name == ".." || name == "/" || strings.ContainsAny(name, "\r\n\x00") {
		name = "download"
	}
	if src.Kind == "image" || src.Kind == "video" {
		ext := map[string]string{"image/png": ".png", "image/jpeg": ".jpg", "image/gif": ".gif", "image/webp": ".webp", "image/bmp": ".bmp", "video/mp4": ".mp4"}[res.Header.Get("Content-Type")]
		if ext != "" {
			name = strings.TrimSuffix(name, path.Ext(name)) + ext
		}
	} else if src.Kind == "voice" {
		ext := strings.ToLower(path.Ext(name))
		if ext != ".amr" && ext != ".silk" {
			name = strings.TrimSuffix(name, path.Ext(name)) + ".amr"
		}
	}
	var key [16]byte
	rand.Read(key[:])
	id := hex.EncodeToString(key[:])
	g.mu.Lock()
	if g.routeDone != route || g.closed {
		g.mu.Unlock()
		file.Close()
		w.WriteHeader(410)
		return
	}
	if g.directFiles == nil {
		g.directFiles = make(map[string]*directFile)
	}
	f := &directFile{file: file, name: name}
	g.directFiles[id] = f
	f.timer = time.AfterFunc(5*time.Minute, func() {
		g.mu.Lock()
		defer g.mu.Unlock()
		if g.directFiles[id] == f {
			delete(g.directFiles, id)
			file.Close()
		}
	})
	g.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"id": id, "name": name})
}
