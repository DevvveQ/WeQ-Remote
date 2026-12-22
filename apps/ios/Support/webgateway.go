package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/tailscale/libtailscale/webgateway"
	"tailscale.com/ipn"
)

var weqGateways struct {
	sync.Mutex
	next   C.int
	active map[C.int]*webgateway.Gateway
}

type embeddedAPI struct {
	mu        sync.Mutex
	addr      string
	origin    string
	secret    string
	closed    bool
	listener  net.Listener
	server    *http.Server
	wake      chan struct{}
	serveDone chan struct{}
	transport *http.Transport
	handler   http.Handler
}

var embeddedAPIs = struct {
	sync.Mutex
	nodes map[C.int]*embeddedAPI
}{nodes: make(map[C.int]*embeddedAPI)}

var tailnetPrefix = netip.MustParsePrefix("100.64.0.0/10")
var pairStatusPath = regexp.MustCompile(`^/v1/pair/[a-f0-9-]{36}$`)

func embeddedTarget(raw string) *url.URL {
	target, err := url.Parse(raw)
	if err != nil || target.Scheme != "http" || target.User != nil || target.Path != "" ||
		target.ForceQuery || target.RawQuery != "" || target.Fragment != "" {
		return nil
	}
	ip, err := netip.ParseAddr(target.Hostname())
	port, portErr := strconv.Atoi(target.Port())
	if err != nil || !tailnetPrefix.Contains(ip) || portErr != nil || port < 1 || port > 65535 {
		return nil
	}
	return target
}

//export WeQEmbeddedAPI
func WeQEmbeddedAPI(node C.int) *C.char {
	embeddedAPIs.Lock()
	defer embeddedAPIs.Unlock()
	if api := embeddedAPIs.nodes[node]; api != nil {
		return C.CString(api.origin)
	}
	server := getServer(node)
	if server == nil {
		return nil
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil
	}
	secret := "/" + rand.Text()
	addr := listener.Addr().String()
	api := &embeddedAPI{
		addr:      addr,
		origin:    "http://" + addr + secret,
		secret:    secret,
		listener:  listener,
		wake:      make(chan struct{}, 1),
		serveDone: make(chan struct{}),
		transport: &http.Transport{DialContext: server.s.Dial, MaxIdleConns: 32, MaxIdleConnsPerHost: 8,
			IdleConnTimeout: 90 * time.Second, ResponseHeaderTimeout: 12 * time.Second},
	}
	api.handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path, authorized := strings.CutPrefix(r.URL.Path, secret+"/")
		if !authorized || r.Host != addr || r.URL.RawQuery != "" {
			http.NotFound(w, r)
			return
		}
		if path == "status" && r.Method == http.MethodGet {
			writeEmbeddedStatus(w, r, server)
			return
		}
		path = "/" + path
		if !(r.Method == http.MethodGet && (path == "/v1/hello" || path == "/v1/status" || pairStatusPath.MatchString(path)) ||
			r.Method == http.MethodPost && path == "/v1/pair") {
			http.NotFound(w, r)
			return
		}
		target := embeddedTarget(r.Header.Get("X-WeQ-Tailnet-Endpoint"))
		if target == nil {
			http.Error(w, "invalid target", http.StatusBadRequest)
			return
		}
		api.request(w, r, target.JoinPath(path))
	})
	api.server = api.newServer()
	embeddedAPIs.nodes[node] = api
	go api.runServer(listener, api.server)
	return C.CString(api.origin)
}

func (api *embeddedAPI) newServer() *http.Server {
	return &http.Server{
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    8192,
		Handler:           api.handler,
	}
}

func (api *embeddedAPI) wakeListener() {
	select {
	case api.wake <- struct{}{}:
	default:
	}
}

func (api *embeddedAPI) runServer(listener net.Listener, server *http.Server) {
	defer close(api.serveDone)
	backoff := 20 * time.Millisecond
	for {
		if listener == nil {
			reopened, err := net.Listen("tcp4", api.addr)
			if err != nil {
				api.mu.Lock()
				closed := api.closed
				api.mu.Unlock()
				if closed {
					return
				}
				timer := time.NewTimer(backoff)
				select {
				case <-api.wake:
					timer.Stop()
					backoff = 20 * time.Millisecond
				case <-timer.C:
					if backoff < time.Second {
						backoff *= 2
					}
				}
				continue
			}
			api.mu.Lock()
			if api.closed {
				api.mu.Unlock()
				_ = reopened.Close()
				return
			}
			server = api.newServer()
			api.listener = reopened
			api.server = server
			api.mu.Unlock()
			listener = reopened
			backoff = 20 * time.Millisecond
		}
		_ = server.Serve(listener)
		_ = listener.Close()
		api.mu.Lock()
		if api.listener == listener {
			api.listener = nil
		}
		if api.server == server {
			api.server = nil
		}
		closed := api.closed
		api.mu.Unlock()
		listener = nil
		server = nil
		if closed {
			return
		}
	}
}

func (api *embeddedAPI) probeListening(timeout time.Duration) (ok bool, refused bool) {
	conn, err := net.DialTimeout("tcp4", api.addr, timeout)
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

func (api *embeddedAPI) ensureListening() bool {
	api.mu.Lock()
	if api.closed {
		api.mu.Unlock()
		return false
	}
	serving := api.listener != nil
	api.mu.Unlock()
	if serving {
		if ok, refused := api.probeListening(500 * time.Millisecond); ok {
			return true
		} else if !refused {
			if ok, _ := api.probeListening(500 * time.Millisecond); ok {
				return true
			}
		}
	}
	api.mu.Lock()
	if api.closed {
		api.mu.Unlock()
		return false
	}
	staleListener := api.listener
	api.mu.Unlock()
	if staleListener != nil {
		_ = staleListener.Close()
	}
	api.wakeListener()
	deadline := time.Now().Add(800 * time.Millisecond)
	for time.Now().Before(deadline) {
		if ok, _ := api.probeListening(200 * time.Millisecond); ok {
			return true
		}
		api.mu.Lock()
		closed := api.closed
		api.mu.Unlock()
		if closed {
			return false
		}
		api.wakeListener()
		time.Sleep(15 * time.Millisecond)
	}
	ok, _ := api.probeListening(200 * time.Millisecond)
	return ok
}

func (api *embeddedAPI) close() {
	api.mu.Lock()
	api.closed = true
	listener := api.listener
	server := api.server
	api.wakeListener()
	api.mu.Unlock()
	if listener != nil {
		_ = listener.Close()
	}
	if server != nil {
		_ = server.Close()
	}
	<-api.serveDone
	api.transport.CloseIdleConnections()
}

func (api *embeddedAPI) request(w http.ResponseWriter, r *http.Request, target *url.URL) {
	defer r.Body.Close()
	var body io.Reader
	if r.Method == http.MethodPost {
		body = http.MaxBytesReader(w, r.Body, 4096)
	}
	req, err := http.NewRequestWithContext(r.Context(), r.Method, target.String(), body)
	if err != nil {
		http.Error(w, "invalid request", http.StatusBadRequest)
		return
	}
	for _, name := range []string{"Accept", "Content-Type", "Authorization", "X-WeQ-Device"} {
		if value := r.Header.Get(name); value != "" {
			req.Header.Set(name, value)
		}
	}
	response, err := api.transport.RoundTrip(req)
	if err != nil {
		w.Header().Set("X-WeQ-Local-Transport-Error", "1")
		http.Error(w, "remote network unavailable", http.StatusBadGateway)
		return
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		w.WriteHeader(response.StatusCode)
		return
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, 65537))
	if err != nil {
		w.Header().Set("X-WeQ-Local-Transport-Error", "1")
		http.Error(w, "remote response interrupted", http.StatusBadGateway)
		return
	}
	if len(data) > 65536 {
		http.Error(w, "response too large", http.StatusRequestEntityTooLarge)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(response.StatusCode)
	_, _ = w.Write(data)
}

func writeEmbeddedStatus(w http.ResponseWriter, r *http.Request, server *server) {
	ctx := r.Context()
	client, err := server.s.LocalClient()
	if err == nil {
		err = func() error {
			watcher, err := client.WatchIPNBus(ctx, ipn.NotifyInitialState)
			if err != nil {
				return err
			}
			defer watcher.Close()
			for {
				event, err := watcher.Next()
				if err != nil {
					return err
				}
				if event.ErrMessage != nil {
					return errors.New("embedded network startup failed")
				}
				if event.State != nil && (*event.State == ipn.Running || *event.State == ipn.NeedsMachineAuth) ||
					event.BrowseToURL != nil && *event.BrowseToURL != "" {
					status, err := client.StatusWithoutPeers(ctx)
					if err != nil {
						return err
					}
					w.Header().Set("Content-Type", "application/json")
					return json.NewEncoder(w).Encode(status)
				}
			}
		}()
	}
	if err != nil && ctx.Err() == nil {
		http.Error(w, "embedded network unavailable", http.StatusBadGateway)
	}
}

//export WeQCloseEmbeddedAPI
func WeQCloseEmbeddedAPI(node C.int) {
	embeddedAPIs.Lock()
	api := embeddedAPIs.nodes[node]
	delete(embeddedAPIs.nodes, node)
	embeddedAPIs.Unlock()
	if api != nil {
		api.close()
	}
}

//export WeQEnsureEmbeddedAPI
func WeQEnsureEmbeddedAPI(node C.int) C.int {
	embeddedAPIs.Lock()
	api := embeddedAPIs.nodes[node]
	embeddedAPIs.Unlock()
	if api != nil && api.ensureListening() {
		return 1
	}
	return 0
}

func weqGateway(id C.int) *webgateway.Gateway {
	weqGateways.Lock()
	defer weqGateways.Unlock()
	return weqGateways.active[id]
}

//export WeQOpenGateway
func WeQOpenGateway(token, secret, cache, storage *C.char) C.int {
	if webgateway.SetWebCacheDirectory(C.GoString(cache)) != nil ||
		webgateway.SetWebStorageDirectory(C.GoString(storage)) != nil {
		return 0
	}
	gateway, err := webgateway.Open(C.GoString(token), C.GoString(secret))
	if err != nil {
		return 0
	}
	weqGateways.Lock()
	defer weqGateways.Unlock()
	if weqGateways.active == nil {
		weqGateways.active = make(map[C.int]*webgateway.Gateway)
	}
	weqGateways.next++
	weqGateways.active[weqGateways.next] = gateway
	return weqGateways.next
}

//export WeQGatewayOrigin
func WeQGatewayOrigin(id C.int) *C.char {
	if gateway := weqGateway(id); gateway != nil {
		return C.CString(gateway.Origin())
	}
	return nil
}

//export WeQGatewayHasRelease
func WeQGatewayHasRelease(id C.int) C.int {
	if gateway := weqGateway(id); gateway != nil && gateway.HasRelease() {
		return 1
	}
	return 0
}

//export WeQReloadGateway
func WeQReloadGateway(id C.int) C.int {
	if gateway := weqGateway(id); gateway != nil && gateway.Reload() {
		return 1
	}
	return 0
}

//export WeQHasCachedWebRelease
func WeQHasCachedWebRelease(directory, token *C.char) C.int {
	if webgateway.HasCachedRelease(C.GoString(directory), C.GoString(token)) {
		return 1
	}
	return 0
}

//export WeQAttachGateway
func WeQAttachGateway(id, node C.int, endpoint, fingerprint, release *C.char, startup C.int) C.int {
	gateway := weqGateway(id)
	target, err := url.Parse(C.GoString(endpoint))
	if gateway == nil || err != nil || target.Host == "" {
		return 0
	}
	var transport *http.Transport
	switch {
	case target.Scheme == "http" && node > 0:
		embeddedAPIs.Lock()
		api := embeddedAPIs.nodes[node]
		embeddedAPIs.Unlock()
		if api == nil || embeddedTarget(target.String()) == nil {
			return 0
		}
		transport = api.transport
	case target.Scheme == "https" && webgateway.Credential(C.GoString(fingerprint)):
		pin := C.GoString(fingerprint)
		transport = &http.Transport{MaxIdleConns: 32, MaxIdleConnsPerHost: 8,
			IdleConnTimeout: 90 * time.Second, ResponseHeaderTimeout: 12 * time.Second, ForceAttemptHTTP2: true}
		transport.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12, InsecureSkipVerify: true,
			VerifyConnection: func(state tls.ConnectionState) error {
				if len(state.PeerCertificates) == 0 {
					return errors.New("certificate unavailable")
				}
				digest := sha256.Sum256(state.PeerCertificates[0].Raw)
				if hex.EncodeToString(digest[:]) != pin {
					return errors.New("computer certificate changed; pair again")
				}
				return nil
			}}
	default:
		return 0
	}
	if startup != 0 {
		gateway.AttachStartup(target, transport, C.GoString(release))
	} else {
		gateway.AttachRelease(target, transport, C.GoString(release))
	}
	return 1
}

//export WeQSetGatewayRelease
func WeQSetGatewayRelease(id C.int, release *C.char) {
	if gateway := weqGateway(id); gateway != nil {
		gateway.SetUpstreamRelease(C.GoString(release))
	}
}

//export WeQEnsureGateway
func WeQEnsureGateway(id C.int) C.int {
	if gateway := weqGateway(id); gateway != nil && gateway.EnsureListening() {
		return 1
	}
	return 0
}

//export WeQStoreGatewayImage
func WeQStoreGatewayImage(id C.int, key, media *C.char, data *C.uchar, count C.int) C.int {
	gateway := weqGateway(id)
	if gateway == nil || key == nil || media == nil || data == nil || count <= 0 || count > webgateway.MaxImageBytes {
		return 0
	}
	body := unsafe.Slice((*byte)(unsafe.Pointer(data)), int(count))
	if gateway.StoreImage(C.GoString(key), C.GoString(media), body) {
		return 1
	}
	return 0
}

//export WeQCloseGateway
func WeQCloseGateway(id C.int) {
	weqGateways.Lock()
	gateway := weqGateways.active[id]
	delete(weqGateways.active, id)
	weqGateways.Unlock()
	if gateway != nil {
		gateway.Close()
	}
}

//export WeQClearComputerCache
func WeQClearComputerCache(cache, token *C.char) {
	webgateway.ClearComputerCache(C.GoString(cache), C.GoString(token))
}
