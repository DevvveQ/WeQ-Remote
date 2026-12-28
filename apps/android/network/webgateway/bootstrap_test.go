package webgateway

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestBootstrapScriptInjectionAndIsolation(t *testing.T) {
	if err := SetWebCacheDirectory(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	token, secret := strings.Repeat("a", 64), strings.Repeat("b", 64)
	const localDocument = `<!doctype html><html><head><script src="/startup-theme.js"></script></head><body>cached</body></html>`
	release := fmt.Sprintf("%x", sha256.Sum256([]byte(localDocument)))
	cache := releaseDirectory(token)
	if err := os.MkdirAll(filepath.Join(cache, release), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cache, "current"), []byte(release), 0600); err != nil {
		t.Fatal(err)
	}
	releaseIndex := filepath.Join(cache, release, "index.html")
	if err := os.WriteFile(releaseIndex, []byte(localDocument), 0600); err != nil {
		t.Fatal(err)
	}

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/live":
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			w.Header().Set("ETag", `"live-v1"`)
			_, _ = io.WriteString(w, `<!doctype html><html><HEAD lang="zh"><title>Live</title></HEAD><body>ok</body></html>`)
		case "/live-gzip":
			var buf bytes.Buffer
			gz := gzip.NewWriter(&buf)
			_, _ = io.WriteString(gz, `<!doctype html><html><head><title>Gzip</title></head><body>ok</body></html>`)
			_ = gz.Close()
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			w.Header().Set("Content-Encoding", "gzip")
			w.Header().Set("ETag", `"gzip-v1"`)
			w.Header().Set("Content-Length", strconv.Itoa(buf.Len()))
			_, _ = w.Write(buf.Bytes())
		case "/api/data":
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"head":"<head>"}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()
	target, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatal(err)
	}

	gateway, err := Open(token, secret)
	if err != nil {
		t.Fatal(err)
	}
	defer gateway.Close()
	gateway.AttachStartup(target, &http.Transport{}, release)

	client := &http.Client{Transport: &http.Transport{DisableCompression: true}}
	fetch := func(path string) (*http.Response, string) {
		t.Helper()
		req, err := http.NewRequest(http.MethodGet, gateway.Origin()+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		body, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatal(err)
		}
		return resp, string(body)
	}

	// 默认关闭（供 iOS 保持原状）：不暴露 bootstrap.js，也不改写 HTML。
	if resp, _ := fetch(bootstrapPath); resp.StatusCode != http.StatusNotFound {
		t.Fatalf("disabled bootstrap route status = %d, want 404", resp.StatusCode)
	}
	if _, body := fetch("/"); strings.Contains(body, bootstrapPath) {
		t.Fatalf("disabled gateway unexpectedly injected bootstrap into cached HTML: %s", body)
	}
	if _, body := fetch("/live"); strings.Contains(body, bootstrapPath) {
		t.Fatalf("disabled gateway unexpectedly injected bootstrap into live HTML: %s", body)
	}

	const scriptBody = "window.__weqTestBootstrap=true;"
	gateway.SetBootstrapScript(scriptBody)

	// 启用后：bootstrap.js 按同源脚本返回。
	resp, body := fetch(bootstrapPath)
	if resp.StatusCode != http.StatusOK || body != scriptBody ||
		!strings.HasPrefix(resp.Header.Get("Content-Type"), "text/javascript") {
		t.Fatalf("bootstrap route = status=%d ct=%q body=%q", resp.StatusCode, resp.Header.Get("Content-Type"), body)
	}

	// 1. serveRelease 注入在 <head> 之后、startup-theme.js 之前，且落盘文件哈希保持不变。
	_, cachedHTML := fetch("/")
	tagPos := strings.Index(cachedHTML, bootstrapScriptTag)
	themePos := strings.Index(cachedHTML, "/startup-theme.js")
	if tagPos < 0 || themePos < 0 || tagPos >= themePos {
		t.Fatalf("cached HTML did not inject bootstrap before startup-theme.js: %s", cachedHTML)
	}
	onDisk, err := os.ReadFile(releaseIndex)
	if err != nil {
		t.Fatal(err)
	}
	if got := fmt.Sprintf("%x", sha256.Sum256(onDisk)); got != release {
		t.Fatalf("on-disk release index.html sha256 changed: %s != %s", got, release)
	}

	// 2. 透传明文 HTML 注入（支持大写/带属性 <HEAD ...>）并更新 Content-Length、移除 ETag。
	liveResp, liveHTML := fetch("/live")
	if !strings.Contains(liveHTML, `<HEAD lang="zh">`+bootstrapScriptTag+`<title>Live</title>`) {
		t.Fatalf("live HTML did not inject bootstrap right after <HEAD>: %s", liveHTML)
	}
	if liveResp.Header.Get("ETag") != "" {
		t.Fatalf("expected ETag to be cleared after injection, got %q", liveResp.Header.Get("ETag"))
	}
	if liveResp.Header.Get("Content-Length") != strconv.Itoa(len(liveHTML)) {
		t.Fatalf("live Content-Length = %q, want %d", liveResp.Header.Get("Content-Length"), len(liveHTML))
	}

	// 3. 透传 gzip HTML 解压注入并清除 Content-Encoding、ETag，重算 Content-Length。
	gzResp, gzHTML := fetch("/live-gzip")
	if !strings.Contains(gzHTML, `<head>`+bootstrapScriptTag+`<title>Gzip</title>`) {
		t.Fatalf("gzip HTML did not inject bootstrap: %s", gzHTML)
	}
	if gzResp.Header.Get("Content-Encoding") != "" || gzResp.Header.Get("ETag") != "" {
		t.Fatalf("gzip headers not cleaned: ce=%q etag=%q", gzResp.Header.Get("Content-Encoding"), gzResp.Header.Get("ETag"))
	}
	if gzResp.Header.Get("Content-Length") != strconv.Itoa(len(gzHTML)) {
		t.Fatalf("gzip Content-Length = %q, want %d", gzResp.Header.Get("Content-Length"), len(gzHTML))
	}

	// 4. 非 HTML 与 /_weq/connect 跳过注入。
	_, apiBody := fetch("/api/data")
	if apiBody != `{"head":"<head>"}` {
		t.Fatalf("json response unexpectedly modified: %s", apiBody)
	}
	_, entryHTML := fetch(accountEntryPath)
	if strings.Contains(entryHTML, bootstrapPath) || !strings.Contains(entryHTML, accountEntryScript) {
		t.Fatalf("account entry page should not be injected: %s", entryHTML)
	}
}

type trackingCloser struct {
	io.Reader
	closed bool
}

func (c *trackingCloser) Close() error {
	c.closed = true
	return nil
}

func TestBootstrapOversizedHTMLPreservesBodyCloser(t *testing.T) {
	token, secret := strings.Repeat("a", 64), strings.Repeat("b", 64)
	gateway, err := Open(token, secret)
	if err != nil {
		t.Fatal(err)
	}
	defer gateway.Close()
	gateway.SetBootstrapScript("window.__weqTestBootstrap=true;")

	large := "<html><head></head><body>" + strings.Repeat("x", maxBootstrapHTMLBytes+1024) + "</body></html>"
	body := &trackingCloser{Reader: strings.NewReader(large)}
	req, err := http.NewRequest(http.MethodGet, "http://127.0.0.1/large", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp := &http.Response{
		StatusCode: http.StatusOK,
		Header:     http.Header{"Content-Type": []string{"text/html; charset=utf-8"}},
		Body:       body,
		Request:    req,
	}
	gateway.injectBootstrapResponse(resp)
	got, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	if err := resp.Body.Close(); err != nil {
		t.Fatal(err)
	}
	if !body.closed {
		t.Fatal("expected oversized response fallback to close original upstream body")
	}
	if string(got) != large {
		t.Fatalf("oversized response body altered: got len=%d want len=%d", len(got), len(large))
	}
}
