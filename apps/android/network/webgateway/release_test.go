package webgateway

import (
	"context"
	"crypto/sha256"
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

func TestOnlineAccountStartupUsesOnlyConfirmedWorkspaceDocument(t *testing.T) {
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
	const localDocument = "<html><head></head><body>local workspace</body></html>"
	const workspacePath = "/_weq/account/target/00000000-0000-0000-0000-000000000001/"
	release := fmt.Sprintf("%x", sha256.Sum256([]byte(localDocument)))
	cache := releaseDirectory(token)
	if err := os.MkdirAll(filepath.Join(cache, release), 0700); err != nil {
		t.Fatal(err)
	}
	for path, content := range map[string]string{"current": release, filepath.Join(release, "index.html"): localDocument} {
		if err := os.WriteFile(filepath.Join(cache, path), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}

	var upstreamEntry, upstreamDocument atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token {
			t.Error("missing upstream authorization")
		}
		switch r.URL.Path {
		case accountEntryPath:
			upstreamEntry.Add(1)
		case accountResumePath:
			want := release
			if r.URL.Query().Get("resume") != "1" {
				want = ""
			}
			if got := r.Header.Get(cachedWorkspaceHeader); got != want {
				t.Errorf("workspace offer = %q, want %q", got, want)
			}
			switch r.URL.Query().Get("last") {
			case "granted":
				w.Header().Set(cachedWorkspaceHeader, release)
			case "different-build":
				w.Header().Set(cachedWorkspaceHeader, strings.Repeat("c", 64))
			case "unavailable":
				http.Error(w, "unavailable", http.StatusForbidden)
				return
			}
			w.Header().Set("Location", workspacePath)
			w.WriteHeader(http.StatusSeeOther)
		case workspacePath:
			upstreamDocument.Add(1)
			_, _ = io.WriteString(w, "live workspace")
		case workspacePath + "trpc/startup.snapshot":
			_, _ = io.WriteString(w, "live snapshot")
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
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	get := func(path, cookie string, wantStatus int) string {
		t.Helper()
		req, err := http.NewRequest(http.MethodGet, gateway.Origin()+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: cookie})
		req.Header.Set(cachedWorkspaceHeader, strings.Repeat("d", 64))
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		data, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatal(err)
		}
		if resp.StatusCode != wantStatus || resp.Header.Get(cachedWorkspaceHeader) != "" {
			t.Fatalf("%s: status=%d, headers=%v, body=%s", path, resp.StatusCode, resp.Header, data)
		}
		return string(data)
	}
	get(accountEntryPath, secret, http.StatusServiceUnavailable)
	gateway.AttachStartup(target, &http.Transport{}, release)
	get(accountEntryPath, strings.Repeat("c", 64), http.StatusForbidden)
	if html := get(accountEntryPath, secret, http.StatusOK); !strings.Contains(html, accountEntryScript) || upstreamEntry.Load() != 0 {
		t.Fatalf("entry did not come from the loopback gateway: %s", html)
	}
	// 工作区只可在本轮账号确认的精确文档请求中复用，其他请求继续由电脑处理。
	get(workspacePath, secret, http.StatusOK)
	for _, selection := range []string{"legacy", "different-build", "unavailable"} {
		status := http.StatusSeeOther
		if selection == "unavailable" {
			status = http.StatusForbidden
		}
		get(accountResumePath+"?resume=1&last="+selection, secret, status)
		if body := get(workspacePath, secret, http.StatusOK); body != "live workspace" {
			t.Fatalf("%s selection unexpectedly reused cached HTML: %s", selection, body)
		}
	}
	before := upstreamDocument.Load()
	get(accountResumePath+"?resume=1&last=granted", secret, http.StatusSeeOther)
	get("/_weq/account/target/00000000-0000-0000-0000-000000000002/", secret, http.StatusNotFound)
	if html := get(workspacePath, secret, http.StatusOK); !strings.Contains(html, "local workspace") || upstreamDocument.Load() != before {
		t.Fatalf("confirmed workspace was requested from the computer: %s", html)
	}
	if body := get(workspacePath+"trpc/startup.snapshot", secret, http.StatusOK); body != "live snapshot" {
		t.Fatalf("workspace snapshot did not use upstream account route: %s", body)
	}
	if body := get(workspacePath, secret, http.StatusOK); body != "live workspace" {
		t.Fatalf("redirect authorization was reused: %s", body)
	}
	get(accountResumePath+"?resume=1&last=granted", secret, http.StatusSeeOther)
	if err := os.Remove(filepath.Join(cache, release, "index.html")); err != nil {
		t.Fatal(err)
	}
	if body := get(workspacePath, secret, http.StatusOK); body != "live workspace" {
		t.Fatalf("missing cached HTML did not fall back: %s", body)
	}
}

func TestReleaseStartsOfflineAndSwitchesOnlyAfterCompleteUpdate(t *testing.T) {
	if err := SetWebCacheDirectory(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	if err := SetWebStorageDirectory(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
		webStorage.Lock()
		webStorage.directory = ""
		webStorage.Unlock()
	})

	token, secret := strings.Repeat("a", 64), strings.Repeat("b", 64)
	var version, sharedDownloads atomic.Int32
	var htmlBodies, unchangedChecks, manualChecks atomic.Int32
	version.Store(1)
	var breakUpdate atomic.Bool
	updateRequested := make(chan struct{}, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token {
			t.Error("missing upstream authorization")
		}
		switch r.URL.Path {
		case "/":
			w.Header().Set("Content-Type", "text/html")
			if r.Header.Get("Cache-Control") == "no-cache" {
				manualChecks.Add(1)
			}
			current := version.Load()
			if current == 4 {
				io.WriteString(w, "<html><head></head><body>online-only Web</body></html>")
				return
			}
			body := fmt.Sprintf(`<html><head>%s<meta name="weq-startup-resources" content='{"version":1,"resources":[{"path":"/assets/shared-A1234567.js"},{"path":"/assets/entry-A123456%d.js"}]}'></head><body>version %d</body></html>`, offlineMarker, current, current)
			tag := fmt.Sprintf(`"weq-release-%x"`, sha256.Sum256([]byte(body)))
			w.Header().Set("ETag", tag)
			if r.Header.Get("If-None-Match") == tag {
				unchangedChecks.Add(1)
				w.WriteHeader(http.StatusNotModified)
				return
			}
			htmlBodies.Add(1)
			io.WriteString(w, body)
		case "/assets/shared-A1234567.js", "/assets/entry-A1234561.js", "/startup-theme.js":
			if r.URL.Path == "/assets/shared-A1234567.js" {
				sharedDownloads.Add(1)
			}
			w.Header().Set("Content-Type", "text/javascript")
			fmt.Fprintln(w, "/* cached code */")
		case "/assets/entry-A1234562.js", "/assets/entry-A1234563.js":
			if breakUpdate.Load() {
				w.WriteHeader(503)
				select {
				case updateRequested <- struct{}{}:
				default:
				}
				return
			}
			w.Header().Set("Content-Type", "text/javascript")
			fmt.Fprintln(w, "/* updated code */")
		case "/trpc/read":
			fmt.Fprintln(w, "live data")
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()
	target, _ := url.Parse(upstream.URL)

	open := func() *Gateway {
		t.Helper()
		g, err := Open(token, secret)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(g.Close)
		return g
	}
	wait := func(match func() bool) {
		t.Helper()
		deadline := time.Now().Add(4 * time.Second)
		for time.Now().Before(deadline) {
			if match() {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatal("release did not reach expected state")
	}
	get := func(g *Gateway, path, cookie string) (int, string) {
		t.Helper()
		req, _ := http.NewRequest("GET", g.Origin()+path, nil)
		req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: cookie})
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		if res.StatusCode == http.StatusOK && strings.HasPrefix(res.Header.Get("Content-Type"), "text/html") {
			policy := res.Header.Get("Content-Security-Policy")
			for _, directive := range []string{"img-src 'self' blob: data: https:;", "media-src 'self' blob: data: https:;", "script-src 'self' 'unsafe-inline';", "frame-src 'none';"} {
				if !strings.Contains(policy, directive) {
					t.Errorf("HTML policy lacks %q: %s", directive, policy)
				}
			}
		}
		body, err := io.ReadAll(res.Body)
		if err != nil {
			t.Fatal(err)
		}
		return res.StatusCode, string(body)
	}

	first := open()
	first.Attach(target, &http.Transport{})
	wait(first.HasRelease)
	first.Close()
	next := open()
	if next.Origin() != first.Origin() {
		t.Fatal("web origin changed after restart")
	}
	if code, _ := get(next, "/", strings.Repeat("c", 64)); code != 403 {
		t.Fatal("cached shell lacked local authentication")
	}
	if code, html := get(next, "/", secret); code != 200 || !strings.Contains(html, "version 1") {
		t.Fatalf("offline shell: %d %q", code, html)
	}
	if code, _ := get(next, "/assets/shared-A1234567.js", secret); code != 200 {
		t.Fatalf("offline chunk: %d", code)
	}
	if code, _ := get(next, "/trpc/read", secret); code != 503 {
		t.Fatalf("offline RPC: %d", code)
	}

	next.Attach(target, &http.Transport{})
	wait(func() bool { return unchangedChecks.Load() == 1 })
	previous := next.release()
	if n := htmlBodies.Load(); n != 1 {
		t.Fatalf("unchanged release downloaded %d HTML bodies, want 1", n)
	}

	breakUpdate.Store(true)
	version.Store(2)
	next.Attach(target, &http.Transport{})
	select {
	case <-updateRequested:
	case <-time.After(4 * time.Second):
		t.Fatal("update did not request changed chunk")
	}
	if _, html := get(next, "/", secret); !strings.Contains(html, "version 1") {
		t.Fatal("incomplete update replaced cached shell")
	}

	breakUpdate.Store(false)
	next.Attach(target, &http.Transport{})
	wait(func() bool { return next.release() != previous })
	if _, html := get(next, "/", secret); !strings.Contains(html, "version 1") {
		t.Fatal("preparing an update changed the document without confirmation")
	}
	if _, version := get(next, updatePath+"?workspace=1", secret); version != previous {
		t.Fatal("legacy release watcher would reload automatically")
	}
	if _, version := get(next, updatePath+"?notice=1", secret); version != next.release() {
		t.Fatal("notice watcher did not see the complete candidate")
	}
	if !next.Reload() || manualChecks.Load() != 1 {
		t.Fatal("manual reload did not revalidate the prepared candidate with the computer")
	}
	if _, html := get(next, "/", secret); !strings.Contains(html, "version 2") {
		t.Fatal("manual reload did not activate candidate")
	}
	if code, body := get(next, "/assets/entry-A1234562.js", secret); code != 200 || !strings.Contains(body, "updated code") {
		t.Fatalf("active shell lacks its changed chunk: %d %q", code, body)
	}
	if code, body := get(next, "/trpc/read", secret); code != 200 || !strings.Contains(body, "live data") {
		t.Fatalf("live RPC did not resume: %d %q", code, body)
	}
	if n := sharedDownloads.Load(); n != 1 {
		t.Fatalf("unchanged chunk downloaded %d times", n)
	}
	// 连接状态仍记录第二版。点击应立即发现第三版，无需等待后台再次检查。
	next.SetUpstreamRelease(next.release())
	version.Store(3)
	breakUpdate.Store(true)
	if next.Reload() || manualChecks.Load() != 2 {
		t.Fatal("manual reload failed to check the computer or accepted incomplete code")
	}
	if _, html := get(next, "/", secret); !strings.Contains(html, "version 2") {
		t.Fatal("failed manual reload replaced the active page")
	}
	breakUpdate.Store(false)
	if !next.Reload() || manualChecks.Load() != 3 {
		t.Fatal("retry should check again immediately, even during the polling cooldown")
	}
	if _, html := get(next, "/", secret); !strings.Contains(html, "version 3") {
		t.Fatal("manual reload did not activate freshly downloaded code")
	}

	cached := next.release()
	version.Store(4)
	if !next.Reload() {
		t.Fatal("manual reload did not allow loading from an online-only computer")
	}
	if _, html := get(next, "/", secret); !strings.Contains(html, "online-only Web") || next.release() != cached {
		t.Fatal("online reload continued serving the previous shell or erased its offline copy")
	}
}

func TestManualReloadPreemptsBlockedBackgroundCheck(t *testing.T) {
	if err := SetWebCacheDirectory(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	checking, canceled := make(chan struct{}), make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Cache-Control") == "no-cache" {
			w.Header().Set("Content-Type", "text/html")
			io.WriteString(w, "<html>online page</html>")
			return
		}
		close(checking)
		<-r.Context().Done()
		close(canceled)
	}))
	t.Cleanup(upstream.Close)
	gateway, err := Open(strings.Repeat("d", 64), strings.Repeat("e", 64))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(gateway.Close)
	target, _ := url.Parse(upstream.URL)
	gateway.Attach(target, &http.Transport{})
	select {
	case <-checking:
	case <-time.After(4 * time.Second):
		t.Fatal("background check did not reach the computer")
	}
	result := make(chan bool, 1)
	go func() { result <- gateway.Reload() }()
	select {
	case ok := <-result:
		if !ok {
			t.Fatal("manual reload did not obtain the online page")
		}
	case <-time.After(4 * time.Second):
		t.Fatal("manual reload waited for the blocked background check")
	}
	select {
	case <-canceled:
	case <-time.After(4 * time.Second):
		t.Fatal("background request was not canceled")
	}
}

func TestStableReleaseDoesNotRequestCodeAgainOnReconnect(t *testing.T) {
	if err := SetWebCacheDirectory(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	const lazy = "/assets/Tool-A1234567.js"
	const shell = `<html><head>` + offlineMarker + `<meta name="weq-offline-code" content='{"version":1,"resources":[{"path":"` + lazy + `"}]}'></head></html>`
	version := fmt.Sprintf("%x", sha256.Sum256([]byte(shell)))
	var codeRequests, dataRequests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/":
			codeRequests.Add(1)
			if r.Header.Get("Accept-Encoding") != "identity" {
				t.Error("requested an HTML variant different from the advertised digest")
			}
			w.Header().Set("Content-Type", "text/html")
			io.WriteString(w, shell)
		case lazy, "/startup-theme.js":
			codeRequests.Add(1)
			w.Header().Set("Content-Type", "text/javascript")
			io.WriteString(w, "export const ready = true;")
		case "/trpc/read":
			dataRequests.Add(1)
			io.WriteString(w, "live")
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()
	target, _ := url.Parse(upstream.URL)
	token, secret := strings.Repeat("d", 64), strings.Repeat("e", 64)
	gateway, err := Open(token, secret)
	if err != nil {
		t.Fatal(err)
	}
	defer gateway.Close()
	gateway.AttachRelease(target, &http.Transport{}, version)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	get := func(path string) string {
		t.Helper()
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, gateway.Origin()+path, nil)
		req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		body, err := io.ReadAll(res.Body)
		if err != nil || res.StatusCode != 200 {
			t.Fatalf("%s: %d %q %v", path, res.StatusCode, body, err)
		}
		return string(body)
	}
	if got := get(updatePath + "?workspace=1&notice=1&since="); got != version {
		t.Fatalf("candidate = %q", got)
	}
	for range 3 {
		gateway.AttachStartup(target, &http.Transport{}, version)
		gateway.SetUpstreamRelease(version)
		gateway.checkRelease(false, false)
		get("/")
		get(updatePath + "?notice=1")
		get(lazy + "?query=1")
		if got := get("/trpc/read"); got != "live" {
			t.Fatalf("business data = %q", got)
		}
	}
	if codeRequests.Load() != 3 || dataRequests.Load() != 3 {
		t.Fatalf("upstream code/data requests: %d/%d", codeRequests.Load(), dataRequests.Load())
	}
}

func TestOnlineStartupNeverFallsBackToAnUnconfirmedCachedDocument(t *testing.T) {
	root := t.TempDir()
	if err := SetWebCacheDirectory(root); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	token, secret, old := strings.Repeat("a", 64), strings.Repeat("b", 64), strings.Repeat("c", 64)
	directory := releaseDirectory(token)
	if err := os.MkdirAll(filepath.Join(directory, old), 0700); err != nil {
		t.Fatal(err)
	}
	for path, value := range map[string]string{"current": old, filepath.Join(old, "index.html"): "cached page"} {
		if err := os.WriteFile(filepath.Join(directory, path), []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if !HasCachedRelease(root, token) || HasCachedRelease(root, secret) {
		t.Fatal("cache discovery must use only this authorization's published document")
	}
	for _, kind := range []struct {
		name, release, body string
		status              int
		attach              bool
	}{
		{"changed", strings.Repeat("d", 64), "current page", 200, true},
		{"legacy", "", "current page", 200, true},
		{"failed", strings.Repeat("e", 64), "unavailable", 503, true},
		{"cached after failure", "", "cached page", 200, false},
	} {
		t.Run(kind.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				if !kind.attach {
					t.Error("cache-only startup contacted the upstream")
				}
				w.Header().Set("Content-Type", "text/html")
				w.WriteHeader(kind.status)
				io.WriteString(w, kind.body)
			}))
			defer upstream.Close()
			gateway, err := Open(token, secret)
			if err != nil {
				t.Fatal(err)
			}
			defer gateway.Close()
			if kind.attach {
				target, _ := url.Parse(upstream.URL)
				gateway.AttachStartup(target, &http.Transport{}, kind.release)
			}
			req, _ := http.NewRequest(http.MethodGet, gateway.Origin()+"/", nil)
			req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
			response, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer response.Body.Close()
			body, err := io.ReadAll(response.Body)
			if err != nil || response.StatusCode != kind.status || string(body) != kind.body {
				t.Fatalf("got %d %q, read error %v", response.StatusCode, body, err)
			}
		})
	}
}

func TestFirstOfflineReleaseWaitsForWorkspace(t *testing.T) {
	if err := SetWebCacheDirectory(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	const asset = "/assets/main-H1234567.js"
	var codeRequests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/":
			w.Header().Set("Content-Type", "text/html")
			fmt.Fprintf(w, `<html><head>%s<meta name="weq-offline-bundle" content='{"version":1,"waitForWorkspace":true,"resources":[{"path":"%s"}]}'></head></html>`, offlineMarker, asset)
		case asset, "/startup-theme.js":
			w.Header().Set("Content-Type", "text/javascript")
			codeRequests.Add(1)
			fmt.Fprintln(w, "/* cached code */")
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()

	token, secret := strings.Repeat("a", 64), strings.Repeat("b", 64)
	gateway, err := Open(token, secret)
	if err != nil {
		t.Fatal(err)
	}
	defer gateway.Close()
	target, _ := url.Parse(upstream.URL)
	gateway.Attach(target, &http.Transport{})
	wait := func(match func() bool) {
		t.Helper()
		deadline := time.Now().Add(4 * time.Second)
		for time.Now().Before(deadline) {
			if match() {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Fatal("release did not reach expected state")
	}
	wait(func() bool {
		gateway.releaseMu.Lock()
		defer gateway.releaseMu.Unlock()
		return gateway.waitingWorkspace
	})
	gateway.checkRelease(false, false)
	if n := codeRequests.Load(); n != 0 || gateway.HasRelease() {
		t.Fatalf("account selection downloaded %d offline resources", n)
	}

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, gateway.Origin()+updatePath+"?workspace=1&since=", nil)
	req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
	response, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("workspace notification: HTTP %d", response.StatusCode)
	}
	body, err := io.ReadAll(response.Body)
	if err != nil || !Credential(string(body)) || string(body) != gateway.release() {
		t.Fatalf("version waiter returned before the complete release: %q, %v", body, err)
	}
	if response.Header.Get("X-WeQ-Local-Release-Wait") != "1" {
		t.Fatal("gateway did not advertise version waiting")
	}
	if n := codeRequests.Load(); n != 2 {
		t.Fatalf("opening workspace downloaded %d resources, want asset and theme", n)
	}
}

func TestWaitForWorkspaceAlsoDefersOfflineDownloadWhenPreviousReleaseExists(t *testing.T) {
	dir := t.TempDir()
	if err := SetWebCacheDirectory(dir); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	token, secret := strings.Repeat("a", 64), strings.Repeat("b", 64)
	prev := strings.Repeat("1", 64)
	relDir := releaseDirectoryAt(dir, token)
	if err := os.MkdirAll(filepath.Join(relDir, prev), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relDir, "current"), []byte(prev), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relDir, prev, "index.html"), []byte("<html>old</html>"), 0600); err != nil {
		t.Fatal(err)
	}
	const asset = "/assets/dev-Abcd1234.js"
	var codeRequests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/":
			w.Header().Set("Content-Type", "text/html")
			fmt.Fprintf(w, `<html><head>%s<meta name="weq-offline-bundle" content='{"version":1,"waitForWorkspace":true,"resources":[{"path":"%s"}]}'></head></html>`, offlineMarker, asset)
		case asset, "/startup-theme.js":
			w.Header().Set("Content-Type", "text/javascript")
			codeRequests.Add(1)
			fmt.Fprintln(w, "/* dev code */")
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()
	gateway, err := Open(token, secret)
	if err != nil {
		t.Fatal(err)
	}
	defer gateway.Close()
	target, _ := url.Parse(upstream.URL)
	gateway.AttachStartup(target, &http.Transport{}, "")
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		gateway.releaseMu.Lock()
		waiting := gateway.waitingWorkspace
		gateway.releaseMu.Unlock()
		if waiting {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if n := codeRequests.Load(); n != 0 {
		t.Fatalf("downloaded %d offline dev chunks before workspace was seen", n)
	}

	req, _ := http.NewRequest(http.MethodGet, gateway.Origin()+updatePath+"?workspace=1&notice=1", nil)
	req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	initial, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || resp.StatusCode != http.StatusOK || string(initial) != "" {
		t.Fatalf("live dev startup reported cached candidate %q (status %d, err %v)", initial, resp.StatusCode, err)
	}

	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if gateway.release() != prev {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if gateway.release() == prev || codeRequests.Load() != 2 {
		t.Fatalf("workspace entry did not refresh dev offline cache: release=%s, codeRequests=%d", gateway.release(), codeRequests.Load())
	}
	if active := gateway.activeRelease.Load().(string); active != "" {
		t.Fatalf("live dev session promoted activeRelease to %s", active)
	}
	req, _ = http.NewRequest(http.MethodGet, gateway.Origin()+updatePath+"?workspace=1&notice=1", nil)
	req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	after, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || resp.StatusCode != http.StatusOK || string(after) != "" {
		t.Fatalf("live dev session reported update banner candidate %q (status %d, err %v)", after, resp.StatusCode, err)
	}
}

func TestFormalUpgradePromotesBaselineWithoutReportingStaleCache(t *testing.T) {
	dir := t.TempDir()
	if err := SetWebCacheDirectory(dir); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	token, secret := strings.Repeat("a", 64), strings.Repeat("b", 64)
	prev := strings.Repeat("1", 64)
	relDir := releaseDirectoryAt(dir, token)
	if err := os.MkdirAll(filepath.Join(relDir, prev), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relDir, "current"), []byte(prev), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relDir, prev, "index.html"), []byte("<html>old</html>"), 0600); err != nil {
		t.Fatal(err)
	}
	const assetB = "/assets/app-B1234567.js"
	const assetC = "/assets/app-C1234567.js"
	shellB := `<html><head>` + offlineMarker + `<meta name="weq-offline-code" content='{"version":1,"waitForWorkspace":true,"resources":[{"path":"` + assetB + `"}]}'></head></html>`
	shellC := `<html><head>` + offlineMarker + `<meta name="weq-offline-code" content='{"version":1,"waitForWorkspace":true,"resources":[{"path":"` + assetC + `"}]}'></head></html>`
	versionB := fmt.Sprintf("%x", sha256.Sum256([]byte(shellB)))
	versionC := fmt.Sprintf("%x", sha256.Sum256([]byte(shellC)))
	var current atomic.Value
	current.Store(shellB)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/":
			w.Header().Set("Content-Type", "text/html")
			io.WriteString(w, current.Load().(string))
		case assetB, assetC, "/startup-theme.js":
			w.Header().Set("Content-Type", "text/javascript")
			fmt.Fprintln(w, "export const ok = true;")
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()
	gateway, err := Open(token, secret)
	if err != nil {
		t.Fatal(err)
	}
	defer gateway.Close()
	target, _ := url.Parse(upstream.URL)
	gateway.AttachStartup(target, &http.Transport{}, versionB)
	get := func(path string) string {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, gateway.Origin()+path, nil)
		req.AddCookie(&http.Cookie{Name: "weq_remote_local", Value: secret})
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		body, err := io.ReadAll(resp.Body)
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("%s: %d %q %v", path, resp.StatusCode, body, err)
		}
		return string(body)
	}
	// First response while activeRelease is empty must NOT expose stale previous build A.
	if got := get(updatePath + "?workspace=1&notice=1"); got != "" {
		t.Fatalf("first formal upgrade notice = %q, want empty", got)
	}
	// Once B is cached, activeRelease promotes to B so the waiter learns baseline B (not A).
	if got := get(updatePath + "?workspace=1&notice=1&since="); got != versionB {
		t.Fatalf("promoted baseline = %q, want %q", got, versionB)
	}
	// A subsequent upgrade B -> C must notify C.
	current.Store(shellC)
	gateway.SetUpstreamRelease(versionC)
	if got := get(updatePath + "?workspace=1&notice=1&since=" + versionB); got != versionC {
		t.Fatalf("upgrade candidate = %q, want %q", got, versionC)
	}
}

func TestOfflineReleaseAllowsMissingOptionalThemeAndNestedFontAssets(t *testing.T) {
	if err := SetWebCacheDirectory(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ClearWebCache()
		sharedWebAssets.Lock()
		sharedWebAssets.directory = ""
		sharedWebAssets.Unlock()
	})
	const script = "/assets/main-H1234567.js"
	const font = "/assets/fonts/inter-A1234567.woff2"
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/":
			w.Header().Set("Content-Type", "text/html")
			fmt.Fprintf(w, `<html><head>%s<meta name="weq-offline-code" content='{"version":1,"resources":[{"path":"%s"},{"path":"%s"}]}'></head></html>`, offlineMarker, script, font)
		case script:
			w.Header().Set("Content-Type", "text/javascript")
			fmt.Fprintln(w, "/* main */")
		case font:
			w.Header().Set("Content-Type", "font/woff2")
			_, _ = w.Write([]byte("wOF2"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()

	gateway, err := Open(strings.Repeat("a", 64), strings.Repeat("b", 64))
	if err != nil {
		t.Fatal(err)
	}
	defer gateway.Close()
	target, _ := url.Parse(upstream.URL)
	gateway.Attach(target, &http.Transport{})
	if !gateway.Reload() || !gateway.HasRelease() {
		t.Fatal("release failed when optional /startup-theme.js was absent or nested woff2 asset was present")
	}
}
