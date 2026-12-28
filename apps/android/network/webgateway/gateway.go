package webgateway

import (
	"context"
	"crypto/subtle"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Gateway struct {
	directActive        int
	directFiles         map[string]*directFile
	server              *http.Server
	listener            net.Listener
	addr                string
	origin              string
	secret              string
	token               string
	mu                  sync.Mutex
	connections         map[net.Conn]struct{}
	serving             bool
	wake                chan struct{}
	serveDone           chan struct{}
	images              map[string]*localImage
	imageReads          int
	closed              bool
	base                *http.Transport
	proxy               *httputil.ReverseProxy
	target              *url.URL
	assets              *http.Transport
	code                *webAssetTransport
	releases            string
	cache               *dataCache
	currentRelease      atomic.Value
	activeRelease       atomic.Value
	upstreamRelease     string        // protected by mu; empty for development and older computers
	liveUnversioned     bool          // protected by mu; true when startup opened a live page without webRelease
	releaseChanged      chan struct{} // protected by mu
	routeDone           chan struct{}
	releaseMu           sync.Mutex
	backgroundRelease   context.CancelFunc // protected by mu
	manualReloads       int                // protected by mu
	lastReleaseRoute    chan struct{}
	lastUpstreamRelease string
	lastReleaseCheck    time.Time
	workspaceSeen       atomic.Bool
	workspaceDocument   workspaceDocument // protected by mu
	waitingWorkspace    bool              // protected by releaseMu
	bootstrapScript     atomic.Value
}

func Open(token, secret string) (*Gateway, error) {
	if !Credential(token) || !Credential(secret) {
		return nil, errors.New("invalid web credential")
	}
	listener, err := listenWebOrigin(token)
	if err != nil {
		return nil, errors.New("网页本地端口不可用，请稍后重新连接")
	}
	addr := listener.Addr().String()
	g := &Gateway{
		listener:       listener,
		addr:           addr,
		origin:         "http://" + addr,
		secret:         secret,
		token:          token,
		connections:    make(map[net.Conn]struct{}),
		serving:        true,
		wake:           make(chan struct{}, 1),
		serveDone:      make(chan struct{}),
		releases:       releaseDirectory(token),
		releaseChanged: make(chan struct{}),
	}
	g.cache = newDataCache(g.releases)
	version := readRelease(g.releases)
	g.currentRelease.Store(version)
	g.activeRelease.Store(version)
	g.bootstrapScript.Store("")
	g.server = g.newServer()
	go g.runServer(listener, g.server)
	return g, nil
}

func (g *Gateway) newServer() *http.Server {
	return &http.Server{
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       30 * time.Second,
		ConnState: func(conn net.Conn, state http.ConnState) {
			g.mu.Lock()
			defer g.mu.Unlock()
			if state == http.StateNew && !g.closed {
				g.connections[conn] = struct{}{}
			}
			if state == http.StateClosed {
				delete(g.connections, conn)
			}
		},
		Handler: http.HandlerFunc(g.serve),
	}
}

func (g *Gateway) wakeListener() {
	select {
	case g.wake <- struct{}{}:
	default:
	}
}

// iOS 后台挂起可能回收本地监听套接字，Serve 意外退出后需按原端口恢复监听以保住 WebView 来源。
func (g *Gateway) runServer(listener net.Listener, server *http.Server) {
	defer close(g.serveDone)
	backoff := 20 * time.Millisecond
	for {
		if listener == nil {
			reopened, err := net.Listen("tcp4", g.addr)
			if err != nil {
				g.mu.Lock()
				closed := g.closed
				g.mu.Unlock()
				if closed {
					return
				}
				timer := time.NewTimer(backoff)
				select {
				case <-g.wake:
					timer.Stop()
					backoff = 20 * time.Millisecond
				case <-timer.C:
					if backoff < time.Second {
						backoff *= 2
					}
				}
				continue
			}
			g.mu.Lock()
			if g.closed {
				g.mu.Unlock()
				_ = reopened.Close()
				return
			}
			server = g.newServer()
			g.listener = reopened
			g.server = server
			g.serving = true
			g.mu.Unlock()
			listener = reopened
			backoff = 20 * time.Millisecond
		}
		_ = server.Serve(listener)
		_ = listener.Close()
		g.mu.Lock()
		if g.listener == listener {
			g.listener = nil
		}
		if g.server == server {
			g.server = nil
		}
		g.serving = false
		closed := g.closed
		g.mu.Unlock()
		listener = nil
		server = nil
		if closed {
			return
		}
	}
}

func (g *Gateway) probeListening(timeout time.Duration) (ok bool, refused bool) {
	conn, err := net.DialTimeout("tcp4", g.addr, timeout)
	if err != nil {
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			return false, false
		}
		return false, true
	}
	_ = conn.Close()
	return true, false
}

// EnsureListening 核实本地监听套接字仍可接受连接，必要时驱逐已失效套接字并立即按原端口重绑。
func (g *Gateway) EnsureListening() bool {
	g.mu.Lock()
	if g.closed {
		g.mu.Unlock()
		return false
	}
	serving := g.serving && g.listener != nil
	g.mu.Unlock()
	if serving {
		if ok, refused := g.probeListening(500 * time.Millisecond); ok {
			return true
		} else if !refused {
			// 调度抖动导致的单次超时不立即拆掉现有套接字，复核确认后再重建。
			if ok, _ := g.probeListening(500 * time.Millisecond); ok {
				return true
			}
		}
	}
	g.mu.Lock()
	if g.closed {
		g.mu.Unlock()
		return false
	}
	staleListener := g.listener
	g.mu.Unlock()
	if staleListener != nil {
		_ = staleListener.Close()
	}
	g.wakeListener()
	deadline := time.Now().Add(800 * time.Millisecond)
	for time.Now().Before(deadline) {
		if ok, _ := g.probeListening(200 * time.Millisecond); ok {
			return true
		}
		g.mu.Lock()
		closed := g.closed
		g.mu.Unlock()
		if closed {
			return false
		}
		g.wakeListener()
		time.Sleep(15 * time.Millisecond)
	}
	ok, _ := g.probeListening(200 * time.Millisecond)
	return ok
}

func Credential(value string) bool {
	return len(value) == 64 && strings.Trim(value, "0123456789abcdef") == ""
}

func (g *Gateway) Origin() string { return g.origin }

func (g *Gateway) Close() {
	g.mu.Lock()
	g.closed = true
	if g.cache != nil {
		g.cache.invalidate()
	}
	for _, image := range g.images {
		image.timer.Stop()
	}
	g.images = nil
	g.detachLocked()
	for conn := range g.connections {
		_ = conn.Close()
	}
	listener := g.listener
	server := g.server
	g.wakeListener()
	g.mu.Unlock()
	if listener != nil {
		_ = listener.Close()
	}
	if server != nil {
		_ = server.Close()
	}
	<-g.serveDone
}

func (g *Gateway) detachLocked() {
	if g.routeDone == nil {
		return
	}
	for _, f := range g.directFiles {
		f.timer.Stop()
		f.file.Close()
	}
	g.directFiles = nil
	close(g.routeDone)
	g.routeDone = nil
	g.proxy = nil
	g.target = nil
	g.upstreamRelease = ""
	g.workspaceDocument = workspaceDocument{}
	if g.code != nil {
		g.code.transfers.cancel()
		g.code = nil
	}
	if g.assets != nil {
		g.assets.CloseIdleConnections()
		g.assets = nil
	}
	for conn := range g.connections {
		_ = conn.Close()
	}
}

func (g *Gateway) Attach(target *url.URL, transport http.RoundTripper) {
	g.AttachRelease(target, transport, "")
}

func (g *Gateway) AttachRelease(target *url.URL, transport http.RoundTripper, version string) {
	g.attachRelease(target, transport, version, false)
}

// AttachStartup uses an offline document only when the authenticated status confirms its version.
func (g *Gateway) AttachStartup(target *url.URL, transport http.RoundTripper, version string) {
	g.attachRelease(target, transport, version, true)
}

func (g *Gateway) attachRelease(target *url.URL, transport http.RoundTripper, version string, startup bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	base, _ := transport.(*http.Transport)
	if g.closed {
		return
	}
	if startup {
		active := ""
		if Credential(version) && version == g.release() {
			active = version
		}
		g.activeRelease.Store(active)
		g.liveUnversioned = active == "" && !Credential(version)
	}
	if base != nil && base == g.base && g.target != nil && target.String() == g.target.String() {
		g.setUpstreamRelease(version, false)
		if !g.serving {
			g.wakeListener()
		}
		return
	}
	g.detachLocked()
	g.routeDone = make(chan struct{})
	routeDone := g.routeDone
	g.base = base
	if base != nil {
		g.assets = base.Clone()
	}
	proxy := httputil.NewSingleHostReverseProxy(target)
	g.code = cachedWebTransport(transport, g.token)
	g.code.transfers = newWebAssetTransfers(g.code)
	proxy.Transport = directTransport{g.code, qqTransport}
	proxy.ModifyResponse = func(response *http.Response) error {
		g.confirmWorkspaceDocument(response, routeDone)
		if g.cache != nil {
			g.cache.captureMedia(response)
		}
		g.injectBootstrapResponse(response)
		g.secure(response.Header)
		return nil
	}
	director := proxy.Director
	proxy.Director = func(r *http.Request) {
		director(r)
		r.Host = target.Host
		r.Header.Set("Authorization", "Bearer "+g.token)
		g.offerWorkspaceDocument(r, routeDone)
		for _, name := range []string{"Origin", "Referer", "X-Forwarded-For", "Forwarded", "Proxy-Authorization"} {
			r.Header.Del(name)
		}
		var cookies []string
		for _, cookie := range r.Cookies() {
			if cookie.Name != "weq_remote_local" && cookie.Name != releaseCookie {
				cookies = append(cookies, cookie.String())
			}
		}
		r.Header.Set("Cookie", strings.Join(cookies, "; "))
	}
	proxy.ErrorHandler = func(w http.ResponseWriter, r *http.Request, _ error) {
		if g.serveCachedMedia(w, r, 0) {
			return
		}
		http.Error(w, "WeQ connection unavailable", http.StatusBadGateway)
	}
	g.proxy = proxy
	g.target = target
	g.setUpstreamRelease(version, true)
	if !g.serving {
		g.wakeListener()
	}
}

func (g *Gateway) SetUpstreamRelease(version string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.setUpstreamRelease(version, false)
	if !g.serving {
		g.wakeListener()
	}
}

// 使用现有鉴权响应得知正式构建号；同一构建无需请求网页。
func (g *Gateway) setUpstreamRelease(version string, attached bool) {
	if !Credential(version) {
		version = ""
	} else {
		g.liveUnversioned = false
	}
	changed := version != g.upstreamRelease
	g.upstreamRelease = version
	if g.target != nil && (attached || changed || (version != "" && version != g.release())) &&
		(version == "" || version != g.release()) {
		go g.refreshRelease(g.target, g.assets, g.code, g.routeDone, version, attached || changed, false)
	}
}

func (g *Gateway) secure(header http.Header) {
	header.Set("Content-Security-Policy", "default-src 'self' blob: data:; img-src 'self' blob: data: https:; media-src 'self' blob: data: https:; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self' "+strings.Replace(g.origin, "http:", "ws:", 1)+"; frame-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
	header.Set("Referrer-Policy", "no-referrer")
}

func (g *Gateway) serve(w http.ResponseWriter, r *http.Request) {
	cookie, err := r.Cookie("weq_remote_local")
	if r.Host != g.addr || err != nil || subtle.ConstantTimeCompare([]byte(cookie.Value), []byte(g.secret)) != 1 || (r.Header.Get("Origin") != "" && r.Header.Get("Origin") != g.origin) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	if g.serveBootstrap(w, r) {
		return
	}
	if g.cache != nil && (r.URL.Path == dataCachePath || strings.HasPrefix(r.URL.Path, dataCachePath+"/")) {
		g.secure(w.Header())
		g.cache.serve(w, r)
		return
	}
	if r.URL.Path == directPath || strings.HasPrefix(r.URL.Path, directPath+"/") {
		g.serveDirect(w, r, qqTransport)
		return
	}
	if id, found := strings.CutPrefix(r.URL.Path, imagePath); found {
		g.serveImage(w, r, id)
		return
	}
	g.mu.Lock()
	proxy := g.proxy
	stable := g.upstreamRelease != ""
	g.mu.Unlock()
	if proxy != nil && r.Method == http.MethodGet && r.URL.Path == accountEntryPath && r.URL.RawQuery == "" {
		serveAccountEntry(w)
		return
	}
	// Dev HMR query variants must reach the running Vite server.
	if (proxy == nil || stable || r.URL.RawQuery == "" || r.URL.Path == "/" || r.URL.Path == updatePath) && g.serveRelease(w, r) {
		return
	}
	if proxy == nil && g.serveCachedMedia(w, r, 0) {
		return
	}
	if proxy != nil && g.serveCachedMedia(w, r, mediaCacheFreshness(r.URL)) {
		return
	}
	if proxy != nil {
		if g.cache != nil {
			r = g.cache.mediaRequest(r)
		}
		proxy.ServeHTTP(w, r)
		return
	}
	// 已访问过的其余哈希分包也可在断网时按原 URL 读取。
	if r.Method == http.MethodGet && hashedWebCode.MatchString(r.URL.Path) {
		response, err := cachedWebTransport(offlineTransport{}, g.token).RoundTrip(r)
		if err == nil {
			defer response.Body.Close()
			g.secure(w.Header())
			for key, values := range response.Header {
				for _, value := range values {
					w.Header().Add(key, value)
				}
			}
			w.WriteHeader(response.StatusCode)
			_, _ = io.Copy(w, response.Body)
			return
		}
	}
	http.Error(w, "WeQ connection unavailable", http.StatusServiceUnavailable)
}

type offlineTransport struct{}

func (offlineTransport) RoundTrip(*http.Request) (*http.Response, error) {
	return nil, errors.New("offline")
}
