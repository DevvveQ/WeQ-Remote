package webgateway

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestDataCacheEvictsLeastRecentlyReadAcrossRecordGroups(t *testing.T) {
	root := t.TempDir()
	cache := newDataCache(filepath.Join(root, "releases", "test"))
	cache.load()
	cache.limit = 3 * 1024
	write := func(name string) {
		t.Helper()
		w := cache.beginEntry(name, cachedDataHeader{Type: "application/json"}, 512, "0")
		if w == nil {
			t.Fatal("cannot start writing cache")
		}
		_, err := io.WriteString(w, strings.Repeat("x", 512))
		if !w.finish(err == nil) {
			t.Fatal("cannot save cache")
		}
	}
	first, second := cacheFileName("head"), cacheFileName("media")
	group := cacheFileName("business") + "-" + cacheFileName("directory")
	write(first)
	write(second)
	write(group)
	file, _, _ := cache.open("head", 0)
	if file == nil {
		t.Fatal("cannot read cache")
	}
	file.Close()
	write(cacheFileName("older page"))
	if _, kept := cache.entries[first]; !kept {
		t.Fatal("recently read head evicted")
	}
	if _, kept := cache.entries[second]; kept {
		t.Fatal("oldest media retained")
	}
	if _, kept := cache.entries[group]; !kept {
		t.Fatal("directory evicted too early")
	}
	if cache.bytes != 3*1024 {
		t.Fatalf("unexpected usage: %v", cache.bytes)
	}

	inflight := cache.begin("new", cachedDataHeader{Type: "application/json"}, 512, "0")
	if inflight == nil {
		t.Fatal("could not start inflight cache write")
	}
	if _, err := io.WriteString(inflight, "old generation"); err != nil {
		t.Fatal(err)
	}
	codeDir := filepath.Join(root, "releases", "test")
	if err := os.MkdirAll(codeDir, 0700); err != nil {
		t.Fatal(err)
	}
	code := filepath.Join(codeDir, "index.html")
	if err := os.WriteFile(code, []byte("code"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := cache.clear(); err != nil {
		t.Fatal(err)
	}
	if inflight.finish(true) {
		t.Fatal("pre-clear request committed after clear")
	}
	if status := cache.status(); status.Bytes != 0 || !status.Cleared {
		t.Fatalf("unexpected status: %+v", status)
	}
	if _, err := os.Stat(code); err != nil {
		t.Fatalf("cleared web code: %v", err)
	}
}

func TestGatewayDataCacheOfflineReplayAndIsolation(t *testing.T) {
	root := t.TempDir()
	token, secret := strings.Repeat("5", 64), strings.Repeat("6", 64)
	g, err := Open(token, secret)
	if err != nil {
		t.Fatal(err)
	}
	g.cache = newDataCache(filepath.Join(root, "releases", "test"))
	defer g.Close()
	scope := `["12345","source-a"]`
	query := url.Values{"weqCacheScope": {scope}}
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		if r.URL.Path != "/_media/unverified" {
			w.Header().Set("X-WeQ-Cache-Scope", url.PathEscape(scope))
		}
		if r.URL.Path == "/_media/segment" {
			w.Header().Set("Content-Range", "bytes 0-1/8")
			w.WriteHeader(206)
			_, _ = io.WriteString(w, "ab")
			return
		}
		_, _ = io.WriteString(w, "abcdefgh")
	}))
	defer upstream.Close()
	target, _ := url.Parse(upstream.URL)
	g.AttachRelease(target, upstream.Client().Transport, "")
	request := func(method, path, body, byteRange string, want int) string {
		t.Helper()
		r, err := http.NewRequest(method, g.origin+path, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		r.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
		r.Header.Set("X-WeQ-Cache-Generation", "0")
		if byteRange != "" {
			r.Header.Set("Range", byteRange)
		}
		response, err := http.DefaultClient.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		data, err := io.ReadAll(response.Body)
		if err != nil || response.StatusCode != want {
			t.Fatalf("%s %s: %v %v %s", method, path, response.StatusCode, err, data)
		}
		return string(data)
	}
	full := "/_media/video?" + query.Encode()
	partial := "/_media/segment?" + query.Encode()
	expect := func(got, want string) {
		t.Helper()
		if got != want {
			t.Fatalf("got %q, want %q", got, want)
		}
	}
	records := dataCachePath + "/queries/" + cacheFileName("directory")
	request("PUT", records, `[{"key":"list","value":{"items":[1]}}]`, "", 204)
	expect(request("GET", records, "", "", 200), `[{"items":[1]}]`)
	expect(request("GET", full+"&cid=old", "", "", 200), "abcdefgh")
	expect(request("GET", partial, "", "bytes=0-1", 206), "ab")
	request("GET", "/_media/unverified?"+query.Encode(), "", "", 200)

	g.mu.Lock()
	g.detachLocked()
	g.mu.Unlock()
	expect(request("GET", full+"&cid=new", "", "bytes=2-4", 206), "cde")
	expect(request("GET", partial, "", "bytes=0-1", 206), "ab")
	request("GET", partial, "", "bytes=2-3", 503)
	request("GET", "/_media/unverified?"+query.Encode(), "", "", 503)
	query.Set("weqCacheScope", `["12345","source-b"]`)
	request("GET", "/_media/video?"+query.Encode(), "", "", 503)

	request("PUT", fmt.Sprintf("%s?limit=%d", dataCachePath, 16*dataCacheMiB), "", "", 200)
	request("DELETE", dataCachePath, "", "", 200)
	expect(request("GET", records, "", "", 200), "[]")
	reopened := newDataCache(filepath.Join(root, "releases", "test"))
	if status := reopened.status(); status.Limit != 16*dataCacheMiB || status.Bytes != 0 || !status.Cleared {
		t.Fatalf("settings did not survive reopen: %+v", status)
	}
}

func TestDataCacheMediaWritesDoNotStarveQueryWrites(t *testing.T) {
	root := t.TempDir()
	cache := newDataCache(filepath.Join(root, "releases", "test"))
	var inflight []*dataCacheWrite
	for i := 0; i < 4; i++ {
		w := cache.beginMedia(fmt.Sprintf("media:%d", i), cachedDataHeader{Type: "video/mp4"}, 1024, "0")
		if w == nil {
			t.Fatalf("media slot %d unavailable", i)
		}
		inflight = append(inflight, w)
	}
	defer func() {
		for _, w := range inflight {
			w.finish(false)
		}
	}()
	query := cache.begin("query:directory", cachedDataHeader{Type: "application/json"}, 64, "0")
	if query == nil {
		t.Fatal("streaming media writes starved business query write")
	}
	_, _ = io.WriteString(query, `{"ok":true}`)
	if !query.finish(true) {
		t.Fatal("business query write failed to commit")
	}
}

func TestDataCacheReloadAndReplaceOldest(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "releases", "test")
	cache := newDataCache(dir)
	write := func(key string, size int) {
		t.Helper()
		w := cache.begin(key, cachedDataHeader{Type: "application/json"}, int64(size), "0")
		if w == nil {
			t.Fatal("cannot begin write")
		}
		_, err := io.WriteString(w, strings.Repeat("x", size))
		if !w.finish(err == nil) {
			t.Fatal("cannot finish write")
		}
	}
	write("a", 512)
	write("b", 512)
	write("c", 512)
	cache = newDataCache(dir)
	cache.load()
	cache.limit = 3072
	oldest := cache.oldest[0].name
	for _, key := range []string{"a", "b", "c"} {
		if cacheFileName(key) == oldest {
			write(key, 1536)
		}
	}
	if cache.entries[oldest] == nil || cache.bytes != 3072 || len(cache.oldest) != 2 {
		t.Fatal("replacement evicted its own record or duplicated the index")
	}
	write("d", 2048)
	if cache.bytes != 2560 || len(cache.entries) != 1 || len(cache.oldest) != 1 || cache.oldest[0] != cache.entries[cacheFileName("d")] {
		t.Fatal("multi-file eviction left stale records")
	}
}

func TestGatewayCachesAssetJsonWithGzipAndLongerEmojiFreshness(t *testing.T) {
	root := t.TempDir()
	token, secret := strings.Repeat("7", 64), strings.Repeat("8", 64)
	g, err := Open(token, secret)
	if err != nil {
		t.Fatal(err)
	}
	g.cache = newDataCache(filepath.Join(root, "releases", "test"))
	defer g.Close()

	const lottiePayload = `{"v":"5.9.0","w":512,"h":512,"layers":[{"ind":1}]}`
	const plainPayload = `{"v":"5.9.0","w":256,"h":256}`
	var gzipHits, plainHits, mediaJsonHits atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/_asset/emoji/324/lottie/324.json":
			gzipHits.Add(1)
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.Header().Set("X-WeQ-Cache-Scope", url.PathEscape("assets"))
			w.Header().Set("Content-Encoding", "gzip")
			var buf bytes.Buffer
			gz := gzip.NewWriter(&buf)
			_, _ = io.WriteString(gz, lottiePayload)
			_ = gz.Close()
			_, _ = w.Write(buf.Bytes())
		case "/_asset/emoji/493/lottie/493.json":
			plainHits.Add(1)
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("X-WeQ-Cache-Scope", url.PathEscape("assets"))
			_, _ = io.WriteString(w, plainPayload)
		case "/_media/business.json":
			mediaJsonHits.Add(1)
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("X-WeQ-Cache-Scope", url.PathEscape(`["12345","source-a"]`))
			_, _ = io.WriteString(w, `{"secret":true}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()
	target, _ := url.Parse(upstream.URL)
	g.AttachRelease(target, upstream.Client().Transport, "")

	client := &http.Client{Transport: &http.Transport{DisableCompression: true}}
	fetch := func(path string, acceptGzip bool) (int, string, string) {
		t.Helper()
		r, err := http.NewRequest(http.MethodGet, g.origin+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		r.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
		if acceptGzip {
			r.Header.Set("Accept-Encoding", "gzip")
		}
		res, err := client.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		var body []byte
		if strings.EqualFold(res.Header.Get("Content-Encoding"), "gzip") {
			gr, err := gzip.NewReader(res.Body)
			if err != nil {
				t.Fatal(err)
			}
			body, err = io.ReadAll(gr)
			_ = gr.Close()
			if err != nil {
				t.Fatal(err)
			}
		} else {
			body, err = io.ReadAll(res.Body)
			if err != nil {
				t.Fatal(err)
			}
		}
		return res.StatusCode, string(body), res.Header.Get("X-WeQ-Data-Cache")
	}

	gzipPath := "/_asset/emoji/324/lottie/324.json?weqCacheScope=assets"
	plainPath := "/_asset/emoji/493/lottie/493.json?weqCacheScope=assets"
	mediaJsonPath := "/_media/business.json?weqCacheScope=" + url.QueryEscape(`["12345","source-a"]`)

	// 1. 首次拉取 gzip 与明文 Lottie JSON，透传并落盘解压原文；第二次在线直接命中本地缓存。
	code, body, cached := fetch(gzipPath, true)
	if code != 200 || body != lottiePayload || cached != "" || gzipHits.Load() != 1 {
		t.Fatalf("first gzip fetch unexpected: code=%d cached=%q hits=%d body=%q", code, cached, gzipHits.Load(), body)
	}
	code, body, cached = fetch(gzipPath, true)
	if code != 200 || body != lottiePayload || cached != "1" || gzipHits.Load() != 1 {
		t.Fatalf("second gzip fetch should hit cache: code=%d cached=%q hits=%d body=%q", code, cached, gzipHits.Load(), body)
	}
	code, body, cached = fetch(plainPath, false)
	if code != 200 || body != plainPayload || plainHits.Load() != 1 {
		t.Fatalf("first plain fetch unexpected: code=%d hits=%d body=%q", code, plainHits.Load(), body)
	}
	code, body, cached = fetch(plainPath, false)
	if code != 200 || body != plainPayload || cached != "1" || plainHits.Load() != 1 {
		t.Fatalf("second plain fetch should hit cache: code=%d cached=%q hits=%d", code, cached, plainHits.Load())
	}

	// 2. /_media/ 下的 application/json 不得进入媒体缓存。
	code, _, _ = fetch(mediaJsonPath, false)
	if code != 200 || mediaJsonHits.Load() != 1 {
		t.Fatalf("first media json unexpected: code=%d hits=%d", code, mediaJsonHits.Load())
	}
	code, _, cached = fetch(mediaJsonPath, false)
	if code != 200 || cached != "" || mediaJsonHits.Load() != 2 {
		t.Fatalf("media json must not be cached: code=%d cached=%q hits=%d", code, cached, mediaJsonHits.Load())
	}

	// 3. 将 /_asset/emoji/ 缓存条目时间拨回 10 分钟前（超过 5m 普通媒体但未超 24h），在线仍应命中本地缓存。
	u, _ := url.Parse(gzipPath)
	entryPath := filepath.Join(g.cache.dir, cacheFileName(mediaCacheKey(u)))
	raw, err := os.ReadFile(entryPath)
	if err != nil {
		t.Fatal(err)
	}
	var hdr cachedDataHeader
	if err := json.Unmarshal(raw[:512], &hdr); err != nil {
		t.Fatal(err)
	}
	hdr.StoredAt = time.Now().Add(-10 * time.Minute)
	enc, _ := json.Marshal(hdr)
	for i := 0; i < 512; i++ {
		raw[i] = ' '
	}
	copy(raw[:512], enc)
	if err := os.WriteFile(entryPath, raw, 0600); err != nil {
		t.Fatal(err)
	}
	code, body, cached = fetch(gzipPath, true)
	if code != 200 || body != lottiePayload || cached != "1" || gzipHits.Load() != 1 {
		t.Fatalf("emoji cache after 10m should still hit locally: code=%d cached=%q hits=%d", code, cached, gzipHits.Load())
	}

	// 4. 断网后仍可离线回放已解压的 Lottie JSON。
	g.mu.Lock()
	g.detachLocked()
	g.mu.Unlock()
	code, body, cached = fetch(gzipPath, true)
	if code != 200 || body != lottiePayload || cached != "1" {
		t.Fatalf("offline replay failed: code=%d cached=%q body=%q", code, cached, body)
	}
}
