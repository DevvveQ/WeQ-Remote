package webgateway

import (
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestWebAssetResponseHeadersDoNotWaitForBody(t *testing.T) {
	reader, writer := io.Pipe()
	defer reader.Close()
	defer writer.Close()
	cache := &webAssetCache{entries: make(map[string]webAsset)}
	transport := &webAssetTransport{cache: cache, base: assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, Header: http.Header{"Cache-Control": {"public, immutable"}, "Content-Type": {"text/javascript"}}, Body: reader, ContentLength: -1}, nil
	})}
	request, _ := http.NewRequest("GET", "http://100.64.0.1:7691/assets/index-Abcd1234.js", nil)
	response := make(chan *http.Response, 1)
	go func() { result, _ := transport.RoundTrip(request); response <- result }()
	var result *http.Response
	select {
	case result = <-response:
	case <-time.After(time.Second):
		t.Fatal("response headers waited for the unread body")
	}
	go func() {
		_, _ = io.WriteString(writer, "first")
		_ = writer.CloseWithError(errors.New("synthetic disconnect"))
	}()
	body, err := io.ReadAll(result.Body)
	_ = result.Body.Close()
	if string(body) != "first" || err == nil {
		t.Fatalf("stream lost data or error: %q %v", body, err)
	}
	if len(cache.entries) != 0 {
		t.Fatal("partial response entered cache")
	}
}

func TestCodeCacheSurvivesProcessMemoryAndRejectsPartialClose(t *testing.T) {
	directory := t.TempDir()
	calls := 0
	base := assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 200, Header: http.Header{"Cache-Control": {"public, immutable"}, "Content-Type": {"text/javascript"}}, Body: io.NopCloser(strings.NewReader("synthetic-code")), ContentLength: 14}, nil
	})
	request, _ := http.NewRequest("GET", "http://100.64.0.1:7691/assets/index-Abcd1234.js", nil)
	open := func() *webAssetTransport {
		return &webAssetTransport{base: base, cache: &webAssetCache{entries: make(map[string]webAsset), directory: directory}}
	}
	first, _ := open().RoundTrip(request)
	_, _ = first.Body.Read(make([]byte, 3))
	_ = first.Body.Close()
	files, _ := filepath.Glob(filepath.Join(directory, "*.bin"))
	if len(files) != 0 {
		t.Fatal("closing a partial response persisted it")
	}
	second, _ := open().RoundTrip(request)
	_, _ = io.Copy(io.Discard, second.Body)
	_ = second.Body.Close()
	key := request.URL.RequestURI() + "\n"
	waitForWebAsset(t, directory, key)
	third, _ := open().RoundTrip(request)
	if got := third.Header.Get("Server-Timing"); !strings.Contains(got, `weq-remote-source;desc="cache"`) {
		t.Fatalf("native cache hit not exposed to WebView: %q", got)
	}
	body, err := io.ReadAll(third.Body)
	_ = third.Body.Close()
	if err != nil || string(body) != "synthetic-code" || calls != 2 {
		t.Fatalf("disk cache missed: calls=%d, body=%q, err=%v", calls, body, err)
	}
	files, _ = filepath.Glob(filepath.Join(directory, "*.bin"))
	if len(files) != 1 {
		t.Fatal("missing atomic cache entry")
	}
	if err := os.WriteFile(files[0], []byte("corrupt"), 0600); err != nil {
		t.Fatal(err)
	}
	res, _ := open().RoundTrip(request)
	_, _ = io.Copy(io.Discard, res.Body)
	_ = res.Body.Close()
	waitForWebAsset(t, directory, key)
	if calls != 3 {
		t.Fatal("corrupt entry prevented refetch")
	}
}

func waitForWebAsset(t *testing.T, directory, key string) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if _, ok := readWebAsset(directory, key); ok {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("complete asset was not persisted")
		}
		time.Sleep(time.Millisecond)
	}
}

func TestWebAssetResponseEOFAndMemoryHitDoNotWaitForDisk(t *testing.T) {
	directory := t.TempDir()
	cache := &webAssetCache{entries: make(map[string]webAsset), directory: directory}
	request, _ := http.NewRequest("GET", "http://100.64.0.1:7691/assets/index-Abcd1234.js", nil)
	key := request.URL.RequestURI() + "\n"
	result := make(chan error, 1)

	webAssetDiskWrites.Lock()
	go func() {
		body := &cachingWebBody{
			source: io.NopCloser(strings.NewReader("synthetic")), cache: cache, key: key, expected: 9,
		}
		_, err := io.Copy(io.Discard, body)
		_ = body.Close()
		if asset, ok := cache.load(key); !ok || string(asset.body) != "synthetic" {
			err = errors.New("complete response was unavailable in memory")
		}
		result <- err
	}()
	select {
	case err := <-result:
		webAssetDiskWrites.Unlock()
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		webAssetDiskWrites.Unlock()
		t.Fatal("response completion or cache lookup waited for disk")
	}
	waitForWebAsset(t, directory, key)
}

func TestClearWebCacheCancelsQueuedPersistence(t *testing.T) {
	directory := t.TempDir()
	if err := SetWebCacheDirectory(directory); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	transport := cachedWebTransport(nil, strings.Repeat("a", 64))
	cache := transport.cache
	webAssetDiskWrites.Lock()
	cache.put("pending", webAsset{body: []byte("synthetic")})
	cleared := make(chan struct{})
	go func() {
		ClearWebCache()
		close(cleared)
	}()
	deadline := time.Now().Add(time.Second)
	for {
		cache.mu.Lock()
		cancelled := cache.disabled && len(cache.pending) == 0
		cache.mu.Unlock()
		if cancelled || time.Now().After(deadline) {
			webAssetDiskWrites.Unlock()
			if !cancelled {
				t.Fatal("clear waited for disk before dropping queued writes")
			}
			break
		}
		time.Sleep(time.Millisecond)
	}
	<-cleared
	if _, err := os.Stat(directory); !os.IsNotExist(err) {
		t.Fatalf("cleared cache directory still exists: %v", err)
	}
}

func TestClearComputerCacheLeavesOtherComputerOfflineData(t *testing.T) {
	directory := t.TempDir()
	if err := SetWebCacheDirectory(directory); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	first, second := strings.Repeat("a", 64), strings.Repeat("b", 64)
	version := strings.Repeat("c", 64)
	storage := t.TempDir()
	if err := SetWebStorageDirectory(storage); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		webStorage.Lock()
		webStorage.directory = ""
		webStorage.Unlock()
	})
	for _, token := range []string{first, second} {
		assets := cachedWebTransport(nil, token).cache
		if !writeWebAsset(assets.directory, "index", webAsset{body: []byte("code")}) {
			t.Fatal("could not seed code cache")
		}
		release := releaseDirectoryAt(directory, token)
		if err := os.MkdirAll(filepath.Join(release, version), 0700); err != nil {
			t.Fatal(err)
		}
		for path, contents := range map[string]string{"current": version, filepath.Join(version, "index.html"): "html"} {
			if err := os.WriteFile(filepath.Join(release, path), []byte(contents), 0600); err != nil {
				t.Fatal(err)
			}
		}
		cache := newDataCache(release)
		if err := os.MkdirAll(cache.dir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(cache.dir, strings.Repeat("d", 64)), []byte("payload"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(cache.settings, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(cache.settings, "limit"), []byte("268435456"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	ClearComputerCache(directory, first)
	if HasCachedRelease(directory, first) || !HasCachedRelease(directory, second) {
		t.Fatal("forgetting one computer did not preserve the other offline document")
	}
	if _, ok := cachedWebTransport(nil, second).cache.load("index"); !ok {
		t.Fatal("forgetting another computer removed current code cache")
	}
	if _, ok := cachedWebTransport(nil, first).cache.load("index"); ok {
		t.Fatal("forgotten computer's code cache was retained")
	}
	firstCache := newDataCache(releaseDirectoryAt(directory, first))
	secondCache := newDataCache(releaseDirectoryAt(directory, second))
	if _, err := os.Stat(firstCache.dir); !os.IsNotExist(err) {
		t.Fatalf("forgotten computer's data cache was retained: %v", err)
	}
	if _, err := os.Stat(firstCache.settings); !os.IsNotExist(err) {
		t.Fatalf("forgotten computer's data settings were retained: %v", err)
	}
	if _, err := os.Stat(filepath.Join(secondCache.dir, strings.Repeat("d", 64))); err != nil {
		t.Fatalf("forgetting one computer removed the other data cache: %v", err)
	}
	if _, err := os.Stat(filepath.Join(secondCache.settings, "limit")); err != nil {
		t.Fatalf("forgetting one computer removed the other data settings: %v", err)
	}
}

func TestWebAssetReuseAcrossRoutesButNotAuthorizations(t *testing.T) {
	ClearWebCache()
	t.Cleanup(ClearWebCache)
	calls := 0
	base := assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 200, Header: http.Header{"Cache-Control": {"public, immutable"}, "Content-Type": {"text/javascript"}}, Body: io.NopCloser(strings.NewReader("code")), ContentLength: 4}, nil
	})
	get := func(endpoint, token string) string {
		req, _ := http.NewRequest("GET", endpoint+"/assets/index-Abcd1234.js", nil)
		res, err := cachedWebTransport(base, token).RoundTrip(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		if body, err := io.ReadAll(res.Body); err != nil || string(body) != "code" {
			t.Fatalf("body = %q, err = %v", body, err)
		}
		return res.Header.Get("Server-Timing")
	}
	first := strings.Repeat("a", 64)
	get("https://192.168.10.2:7691", first)
	if got := get("http://100.64.0.10:7691", first); !strings.Contains(got, `desc="cache"`) || calls != 1 {
		t.Fatalf("route switch missed: %q, calls = %d", got, calls)
	}
	if got := get("http://100.64.0.10:7691", strings.Repeat("b", 64)); !strings.Contains(got, `desc="network"`) || calls != 2 {
		t.Fatalf("authorization reused a different cache: %q, calls = %d", got, calls)
	}
}

type assetRoundTripFunc func(*http.Request) (*http.Response, error)

func (f assetRoundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestWebAssetSourceHandlesLegacyEmptyHeaders(t *testing.T) {
	request, _ := http.NewRequest("GET", "http://100.64.0.1:7691/assets/index-Abcd1234.js", nil)
	key := request.URL.RequestURI() + "\n"
	transport := &webAssetTransport{cache: &webAssetCache{entries: map[string]webAsset{key: {body: []byte("cached")}}}}
	response, err := transport.RoundTrip(request)
	if err != nil || response.Header.Get("Server-Timing") != `weq-remote-source;desc="cache"` {
		t.Fatalf("legacy cache headers: %v %v", response, err)
	}
	_ = response.Body.Close()
}

func TestWebAssetCacheRejectsUnsafeResponses(t *testing.T) {
	for _, kind := range []string{"private", "no-store", "no-cache", "private=\"Set-Cookie\"", "no-cache=\"Authorization\"", "cookie", "vary", "error", "html"} {
		t.Run(kind, func(t *testing.T) {
			calls := 0
			transport := &webAssetTransport{cache: &webAssetCache{entries: make(map[string]webAsset)}, base: assetRoundTripFunc(func(r *http.Request) (*http.Response, error) {
				calls++
				header := http.Header{"Cache-Control": {"public, max-age=31536000, immutable"}, "Content-Type": {"text/javascript"}}
				status := 200
				switch kind {
				case "private", "no-store", "no-cache", "private=\"Set-Cookie\"", "no-cache=\"Authorization\"":
					header.Add("Cache-Control", kind)
				case "cookie":
					header.Set("Set-Cookie", "synthetic=value")
				case "vary":
					header.Add("Vary", "Cookie")
				case "error":
					status = 401
				case "html":
					header.Set("Content-Type", "text/html")
				}
				return &http.Response{StatusCode: status, Header: header, Body: io.NopCloser(strings.NewReader("synthetic")), ContentLength: 9}, nil
			})}
			for i := 0; i < 2; i++ {
				req, _ := http.NewRequest("GET", "http://100.64.0.1:7691/assets/index-Abcd1234.js", nil)
				res, err := transport.RoundTrip(req)
				if err != nil {
					t.Fatal(err)
				}
				_, _ = io.Copy(io.Discard, res.Body)
				_ = res.Body.Close()
			}
			if calls != 2 {
				t.Fatal("unsafe response was cached")
			}
		})
	}
}

func TestWebAssetCacheBoundsAndOversizeStreaming(t *testing.T) {
	cache := &webAssetCache{entries: make(map[string]webAsset)}
	body := strings.Repeat("x", 5<<20)
	transport := &webAssetTransport{cache: cache, base: assetRoundTripFunc(func(r *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, Header: http.Header{"Cache-Control": {"public, immutable"}, "Content-Type": {"text/javascript"}}, Body: io.NopCloser(strings.NewReader(body)), ContentLength: -1}, nil
	})}
	for _, name := range []string{"first", "second", "third"} {
		req, _ := http.NewRequest("GET", "http://100.64.0.1:7691/assets/"+name+"-Abcd1234.js", nil)
		res, err := transport.RoundTrip(req)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = io.Copy(io.Discard, res.Body)
		_ = res.Body.Close()
		if cache.size > webAssetBudget {
			t.Fatal("cache exceeded memory budget")
		}
	}
	body = strings.Repeat("z", webAssetLimit+20)
	req, _ := http.NewRequest("GET", "http://100.64.0.1:7691/assets/large-Abcd1234.js", nil)
	res, err := transport.RoundTrip(req)
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(res.Body)
	_ = res.Body.Close()
	if err != nil || string(data) != body {
		t.Fatal("oversized stream was truncated")
	}
	if _, found := cache.entries[req.URL.RequestURI()+"\n"]; found {
		t.Fatal("oversized asset entered cache")
	}
}
