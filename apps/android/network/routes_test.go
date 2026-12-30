package androidnet

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestPendingRouteCanStopDuringEnrollment(t *testing.T) {
	client, err := NewPendingMultiClient(t.TempDir(), `["http://100.64.0.10:7691"]`, strings.Repeat("f", 64), "", "")
	if err != nil {
		t.Fatal(err)
	}
	started := make(chan struct{})
	client.routes.open = func(ctx context.Context, _ string) (*Client, error) {
		close(started)
		<-ctx.Done()
		return nil, ctx.Err()
	}
	result := make(chan error, 1)
	go func() { result <- client.ConnectRoutes() }()
	select {
	case <-started:
	case <-time.After(time.Second):
		t.Fatal("route selection did not start")
	}
	closed := make(chan struct{})
	go func() { client.Close(); close(closed) }()
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("stop waited for enrollment timeout")
	}
	if err := <-result; err == nil {
		t.Fatal("stopped selection unexpectedly succeeded")
	}
	if err := client.ConnectRoutes(); err == nil {
		t.Fatal("closed connection restarted")
	}
}

func TestMultiRouteStopCancelsAuthenticatedRequest(t *testing.T) {
	endpoint := "https://192.168.1.8:7691"
	client, err := NewPendingMultiClient(t.TempDir(), `["`+endpoint+`"]`, strings.Repeat("f", 64), "", "")
	if err != nil {
		t.Fatal(err)
	}
	started := make(chan struct{})
	client.routes.open = func(_ context.Context, address string) (*Client, error) {
		return &Client{directEndpoint: address, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			if req.URL.Path == "/v1/status" {
				close(started)
				<-req.Context().Done()
				return nil, req.Context().Err()
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1}`)), Header: make(http.Header)}, nil
		})}}, nil
	}
	if err := client.ConnectRoutes(); err != nil {
		t.Fatal(err)
	}
	result := make(chan error, 1)
	go func() {
		_, err := client.Request(endpoint, "/v1/status", "GET", strings.Repeat("a", 64), "")
		result <- err
	}()
	select {
	case <-started:
	case <-time.After(time.Second):
		t.Fatal("status request did not start")
	}
	closed := make(chan struct{})
	go func() { client.Close(); close(closed) }()
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("stop waited for HTTP timeout")
	}
	if err := <-result; err == nil {
		t.Fatal("stopped request unexpectedly succeeded")
	}
}

func TestFastRouteDoesNotWaitForBlackholedFirstAddress(t *testing.T) {
	slow, fast := "https://192.168.1.8:7691", "https://100.64.0.10:7692"
	routes := &remoteRoutes{endpoints: []string{slow, fast}, clients: make(map[string]*Client)}
	routes.open = func(_ context.Context, endpoint string) (*Client, error) {
		ctx, cancel := context.WithCancel(context.Background())
		return &Client{directEndpoint: endpoint, ctx: ctx, cancel: cancel, http: &http.Client{Transport: assetRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			if endpoint == slow {
				select {
				case <-req.Context().Done():
					return nil, req.Context().Err()
				case <-time.After(2 * time.Second):
					return nil, errors.New("offline")
				}
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1}`)), Header: make(http.Header)}, nil
		})}}, nil
	}
	defer routes.close()
	start := time.Now()
	if err := routes.selectRoute(); err != nil {
		t.Fatal(err)
	}
	if routes.endpoint != fast || time.Since(start) >= time.Second {
		t.Fatal("fast route was blocked by the first address", time.Since(start))
	}
}

func TestDirectRouteDoesNotWaitForEmbeddedEnrollment(t *testing.T) {
	embedded, direct := "http://100.64.0.10:7691", "https://192.168.1.8:7691"
	canceled := make(chan struct{})
	started := make(chan struct{})
	finishing := make(chan struct{})
	defer close(finishing)
	routes := &remoteRoutes{endpoints: []string{embedded, direct}, clients: make(map[string]*Client)}
	routes.open = func(ctx context.Context, endpoint string) (*Client, error) {
		if endpoint == embedded {
			close(started)
			<-ctx.Done()
			close(canceled)
			<-finishing // tsnet 启动中的调用可能仍需完成清理。
			return nil, ctx.Err()
		}
		select {
		case <-started:
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Second):
			return nil, errors.New("embedded probe did not start concurrently")
		}
		clientCtx, cancel := context.WithCancel(context.Background())
		return &Client{directEndpoint: endpoint, ctx: clientCtx, cancel: cancel, http: &http.Client{Transport: assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1}`)), Header: make(http.Header)}, nil
		})}}, nil
	}
	defer routes.close()
	selected := make(chan error, 1)
	go func() { selected <- routes.selectRoute() }()
	select {
	case err := <-selected:
		if err != nil || routes.endpoint != direct {
			t.Fatalf("direct route failed: %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("direct route waited for enrollment cleanup")
	}
	select {
	case <-canceled:
	case <-time.After(time.Second):
		t.Fatal("direct route did not cancel the embedded probe")
	}
	if (&Client{routes: routes}).UsesEmbeddedNetwork() {
		t.Fatal("direct connection must not replace the saved embedded identity")
	}
}

func TestAuthenticatedRouteUpdateReplacesStaleAddressesAndRecovers(t *testing.T) {
	stale, fresh := "https://192.168.1.8:7691", "https://192.168.2.9:7691"
	system, embedded := "https://100.64.0.10:7692", "http://100.64.0.10:7691"
	pin, token := strings.Repeat("f", 64), strings.Repeat("a", 64)
	routes := &remoteRoutes{endpoints: []string{stale, system}, pin: pin, clients: make(map[string]*Client), probeToken: token}
	systemOffline := false
	routes.open = func(_ context.Context, endpoint string) (*Client, error) {
		if endpoint == embedded {
			return nil, errors.New("system-only pairing started embedded Tailscale")
		}
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
			switch {
			case endpoint == stale:
				return nil, errPinnedCertificate
			case endpoint == system && systemOffline:
				return nil, errors.New("Tailscale unavailable")
			default:
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true}`)), Header: make(http.Header)}, nil
			}
		})}}, nil
	}
	defer routes.close()
	client := &Client{routes: routes}
	if err := routes.selectRoute(); err != nil || routes.endpoint != system {
		t.Fatal("stale LAN pin blocked authenticated Tailscale", err)
	}
	raw := `{"endpoints":["` + fresh + `","` + embedded + `"],"fingerprint":"` + pin + `"}`
	if valid := client.RefreshRoutes(stale, token, pin, raw, false); !strings.Contains(valid, fresh) || strings.Contains(valid, embedded) {
		t.Fatalf("unexpected stored routes: %s", valid)
	}
	if client.RefreshRoutes(stale, token, pin, strings.Replace(raw, pin, strings.Repeat("0", 64), 1), false) != "" {
		t.Fatal("authenticated status replaced the existing pin")
	}
	systemOffline = true
	if _, err := client.CheckConnection(stale, token, 1000, true); err != nil || routes.endpoint != fresh {
		t.Fatal("recovery did not use the refreshed LAN address", err)
	}
}

func TestMultiRouteUsesPinnedTLSBeforeSinglePairPost(t *testing.T) {
	var posts atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if req.URL.Path == "/v1/pair" {
			posts.Add(1)
			w.WriteHeader(201)
		}
		_, _ = io.WriteString(w, `{"product":"WeQ Remote","protocol":1}`)
	}))
	defer server.Close()
	digest := sha256.Sum256(server.Certificate().Raw)
	pin := hex.EncodeToString(digest[:])
	lan, second := "https://192.168.1.8:7691", "https://192.168.2.8:7691"
	for _, badPin := range []bool{false, true} {
		routes := &remoteRoutes{endpoints: []string{lan, second}, clients: make(map[string]*Client)}
		routes.open = func(_ context.Context, endpoint string) (*Client, error) {
			fingerprint := pin
			if badPin {
				fingerprint = strings.Repeat("0", 64)
			}
			client, err := NewDirectClient(endpoint, fingerprint)
			if err != nil {
				return nil, err
			}
			client.http.Transport.(*http.Transport).DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
			}
			return client, nil
		}
		err := routes.selectRoute()
		if badPin {
			if !errors.Is(err, errPinnedCertificate) {
				t.Fatal("certificate mismatch must stop route selection")
			}
		} else {
			if err != nil {
				t.Fatal(err)
			}
			if _, err := routes.request(lan, "/v1/pair", "POST", "", `{}`); err != nil {
				t.Fatal(err)
			}
			if posts.Load() != 1 {
				t.Fatal("pair request was repeated")
			}
		}
		routes.close()
	}
}

func TestMultiRouteProbeAndReconnect(t *testing.T) {
	lan, tail := "https://192.168.1.8:7691", "http://100.64.0.10:7691"
	down := map[string]bool{lan: true}
	var requests []string
	var fixtureMu sync.Mutex
	deny := false
	requestCount := func() int {
		fixtureMu.Lock()
		defer fixtureMu.Unlock()
		return len(requests)
	}
	routes := &remoteRoutes{endpoints: []string{lan, tail}, clients: make(map[string]*Client)}
	routes.open = func(_ context.Context, endpoint string) (*Client, error) {
		client := &Client{ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			fixtureMu.Lock()
			defer fixtureMu.Unlock()
			// 败选探测可能还在收尾；已取消的探测不应计入下一次请求。
			if err := req.Context().Err(); err != nil {
				return nil, err
			}
			requests = append(requests, req.Method+" "+endpoint+req.URL.Path)
			if down[endpoint] {
				return nil, errors.New("offline")
			}
			status, body := 200, `{"product":"WeQ Remote","protocol":1}`
			if req.URL.Path != "/v1/hello" && deny {
				status, body = 401, `{}`
			}
			return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(body)), Header: make(http.Header)}, nil
		})}}
		if strings.HasPrefix(endpoint, "https:") {
			client.directEndpoint = endpoint
		}
		return client, nil
	}
	defer routes.close()
	if err := routes.selectRoute(); err != nil {
		t.Fatal(err)
	}
	if routes.endpoint != tail {
		t.Fatal("did not fall back to embedded route")
	}
	client := &Client{routes: routes}
	if _, err := client.OpenWeb(lan, strings.Repeat("a", 64), strings.Repeat("b", 64)); err != nil || !client.HasWeb() {
		t.Fatal("active route did not open a Web proxy", err)
	}
	if _, err := routes.request(lan, "/v1/pair", "POST", "", `{}`); err != nil {
		t.Fatal(err)
	}
	posts := 0
	fixtureMu.Lock()
	for _, request := range requests {
		if strings.HasPrefix(request, "POST ") {
			posts++
		}
	}
	fixtureMu.Unlock()
	if posts != 1 {
		t.Fatal("pairing invitation was submitted more than once")
	}
	if _, err := routes.request(lan, "/v1/status", "GET", strings.Repeat("a", 64), ""); err != nil || !client.HasWeb() {
		t.Fatal("same-route foreground verification discarded the Web proxy", err)
	}
	fixtureMu.Lock()
	down[lan], down[tail] = false, true
	fixtureMu.Unlock()
	if _, err := routes.request(lan, "/v1/status", "GET", strings.Repeat("a", 64), ""); err != nil {
		t.Fatal(err)
	}
	if routes.endpoint != lan {
		t.Fatal("GET did not reconnect through LAN")
	}
	if client.HasWeb() {
		t.Fatal("route change must report that the old Web proxy needs replacing")
	}
	fixtureMu.Lock()
	deny = true
	fixtureMu.Unlock()
	before := requestCount()
	raw, err := routes.request(lan, "/v1/status", "GET", strings.Repeat("a", 64), "")
	var response struct {
		Status int `json:"status"`
	}
	if err != nil || json.Unmarshal([]byte(raw), &response) != nil || response.Status != 401 || requestCount() != before+1 {
		t.Fatal("authorization failure must not trigger route fallback")
	}
	fixtureMu.Lock()
	down[lan] = true
	fixtureMu.Unlock()
	before = requestCount()
	if _, err := routes.request(lan, "/v1/pair", "POST", "", `{}`); err == nil {
		t.Fatal("offline pairing unexpectedly succeeded")
	}
	if requestCount() != before+1 {
		t.Fatal("POST was retried after an ambiguous network failure")
	}
}

func TestMultiRoutesRejectInvalidDestinationsBeforeStartingNetwork(t *testing.T) {
	pin := strings.Repeat("f", 64)
	for _, endpoints := range [][]string{nil, {"http://192.168.1.8:80"}, {"https://8.8.8.8:80"}, {"https://192.168.1.8:7691", "https://192.168.1.8:7691"}} {
		raw, _ := json.Marshal(endpoints)
		if _, err := NewMultiClient(t.TempDir(), string(raw), pin, "", ""); err == nil {
			t.Fatal("invalid routes accepted")
		}
	}
}

func TestRestoreProbeReusesAuthenticatedStatus(t *testing.T) {
	lan := "https://192.168.1.8:7691"
	token := strings.Repeat("a", 64)
	var requests []string
	routes := &remoteRoutes{endpoints: []string{lan}, clients: make(map[string]*Client), probeToken: token}
	routes.open = func(_ context.Context, endpoint string) (*Client, error) {
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			requests = append(requests, req.Method+" "+req.URL.Path)
			if req.Header.Get("Authorization") != "Bearer "+token {
				return &http.Response{StatusCode: 401, Body: io.NopCloser(strings.NewReader(`{}`)), Header: make(http.Header)}, nil
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true}`)), Header: make(http.Header)}, nil
		})}}, nil
	}
	defer routes.close()
	if err := routes.selectRoute(); err != nil {
		t.Fatal(err)
	}
	client := &Client{routes: routes}
	raw, err := client.Request(lan, "/v1/status", "GET", token, "")
	if err != nil {
		t.Fatal(err)
	}
	var envelope struct {
		Status int    `json:"status"`
		Body   string `json:"body"`
	}
	if json.Unmarshal([]byte(raw), &envelope) != nil || envelope.Status != 200 {
		t.Fatal("initial route probe was not reused for the first status request")
	}
	if len(requests) != 1 || requests[0] != "GET /v1/status" {
		t.Fatalf("restore verified the connection more than once: %v", requests)
	}
	if _, err := client.Request(lan, "/v1/status", "GET", token, ""); err != nil {
		t.Fatal(err)
	}
	if len(requests) != 2 {
		t.Fatalf("cached probe answered more than one request: %v", requests)
	}
}

func TestRestoreProbeRejectsRevokedDevice(t *testing.T) {
	lan := "https://192.168.1.8:7691"
	token := strings.Repeat("b", 64)
	routes := &remoteRoutes{endpoints: []string{lan}, clients: make(map[string]*Client), probeToken: token}
	routes.open = func(_ context.Context, endpoint string) (*Client, error) {
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
			return &http.Response{StatusCode: 401, Body: io.NopCloser(strings.NewReader(`{"error":"设备未授权"}`)), Header: make(http.Header)}, nil
		})}}, nil
	}
	defer routes.close()
	err := routes.selectRoute()
	if err == nil || !strings.Contains(err.Error(), "设备未授权") {
		t.Fatalf("revoked device must stop route selection, got %v", err)
	}
}

func TestActiveEndpointReportsWinningRouteAndPinBlocksFallback(t *testing.T) {
	first, second, third := "https://192.168.1.8:7691", "https://100.64.0.10:7692", "https://192.168.2.9:7691"
	pin, token := strings.Repeat("f", 64), strings.Repeat("a", 64)
	down := map[string]bool{first: true}
	var mu sync.Mutex
	routes := &remoteRoutes{endpoints: []string{first, second}, pin: pin, clients: make(map[string]*Client), probeToken: token}
	routes.open = func(_ context.Context, endpoint string) (*Client, error) {
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
			mu.Lock()
			offline := down[endpoint]
			mu.Unlock()
			if offline {
				return nil, errors.New("offline")
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true}`)), Header: make(http.Header)}, nil
		})}}, nil
	}
	defer routes.close()
	client := &Client{routes: routes}
	if err := client.ConnectRoutes(); err != nil {
		t.Fatal(err)
	}
	if got := client.ActiveEndpoint(); got != second {
		t.Fatalf("ActiveEndpoint() = %q, want %q", got, second)
	}

	pinnedRoutes := &remoteRoutes{endpoints: []string{second}, pin: pin, clients: make(map[string]*Client), probeToken: token}
	pinnedRoutes.open = routes.open
	defer pinnedRoutes.close()
	pinnedClient := &Client{routes: pinnedRoutes}
	pinnedClient.PinRoute()
	if err := pinnedClient.ConnectRoutes(); err != nil {
		t.Fatal(err)
	}
	rawCatalog := `{"endpoints":["` + third + `","` + second + `"],"fingerprint":"` + pin + `"}`
	refreshed := pinnedClient.RefreshRoutes(second, token, pin, rawCatalog, false)
	if !strings.Contains(refreshed, third) {
		t.Fatalf("expected full refreshed catalog to be returned, got %q", refreshed)
	}
	mu.Lock()
	down[second] = true
	mu.Unlock()
	if _, err := pinnedClient.CheckConnection(second, token, 500, true); err == nil {
		t.Fatal("pinned client unexpectedly fell back to refreshed route")
	}
}

func TestProbeRoutesReportsLatencyAndErrorsWithoutStartingEmbedded(t *testing.T) {
	lan, system, embedded, badCert := "https://192.168.1.8:7691", "https://100.64.0.10:7692", "http://100.64.0.10:7691", "https://192.168.1.9:7691"
	pin, token := strings.Repeat("f", 64), strings.Repeat("a", 64)
	rawEndpoints, _ := json.Marshal([]string{lan, system, embedded, badCert})
	network := NewNetwork()
	encoded := network.probeRoutes(t.TempDir(), string(rawEndpoints), pin, token, 500, func(ctx context.Context, endpoint string) (*Client, bool, error) {
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			switch endpoint {
			case lan:
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true}`)), Header: make(http.Header)}, nil
			case system:
				return &http.Response{StatusCode: 401, Body: io.NopCloser(strings.NewReader(`{}`)), Header: make(http.Header)}, nil
			case badCert:
				return nil, errPinnedCertificate
			default:
				return nil, errors.New("unexpected embedded dial")
			}
		})}}, false, nil
	})
	var results []routeProbeResult
	if err := json.Unmarshal([]byte(encoded), &results); err != nil {
		t.Fatalf("invalid probe JSON %q: %v", encoded, err)
	}
	if len(results) != 4 || !results[0].OK || results[0].ConnectMs == nil || results[1].Error != "未授权" || results[2].Error != "不可达" || results[3].Error != "证书不匹配" {
		t.Fatalf("unexpected probe results: %+v", results)
	}
	warmFailCalls := 0
	fallbackEncoded := network.probeRoutes(t.TempDir(), `["`+lan+`"]`, pin, token, 500, func(ctx context.Context, endpoint string) (*Client, bool, error) {
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			warmFailCalls++
			if warmFailCalls == 1 {
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true}`)), Header: make(http.Header)}, nil
			}
			return nil, errors.New("warm probe failed")
		})}}, false, nil
	})
	var fallbackRes []routeProbeResult
	if err := json.Unmarshal([]byte(fallbackEncoded), &fallbackRes); err != nil || len(fallbackRes) != 1 || !fallbackRes[0].OK || fallbackRes[0].ConnectMs != nil {
		t.Fatalf("unexpected warm-fallback probe result: %s", fallbackEncoded)
	}
	embeddedOnly := network.ProbeRoutes(t.TempDir(), `["`+embedded+`"]`, "", token, 500)
	var embeddedRes []routeProbeResult
	if err := json.Unmarshal([]byte(embeddedOnly), &embeddedRes); err != nil || len(embeddedRes) != 1 || embeddedRes[0].OK || embeddedRes[0].Error != "内嵌网络未启动" {
		t.Fatalf("unexpected idle embedded probe result: %s", embeddedOnly)
	}
}

func TestManualEndpointsSurviveRefreshAndExpandLocalCap(t *testing.T) {
	reported, manual := "https://192.168.1.8:7691", "https://10.0.0.9:7691"
	pin, token := strings.Repeat("f", 64), strings.Repeat("a", 64)
	down := map[string]bool{}
	var mu sync.Mutex
	routes := &remoteRoutes{endpoints: []string{reported}, pin: pin, clients: make(map[string]*Client), probeToken: token}
	routes.open = func(_ context.Context, endpoint string) (*Client, error) {
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
			mu.Lock()
			offline := down[endpoint]
			mu.Unlock()
			if offline {
				return nil, errors.New("offline")
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true}`)), Header: make(http.Header)}, nil
		})}}, nil
	}
	defer routes.close()
	client := &Client{routes: routes}
	client.SetManualEndpoints(`["`+manual+`","http://100.64.0.10:7691"]`, false)
	if err := client.ConnectRoutes(); err != nil {
		t.Fatal(err)
	}
	rawCatalog := `{"endpoints":["` + reported + `"],"fingerprint":"` + pin + `"}`
	if refreshed := client.RefreshRoutes(reported, token, pin, rawCatalog, false); strings.Contains(refreshed, manual) {
		t.Fatalf("RefreshRoutes should only return computer catalog, got %s", refreshed)
	}
	// 电脑上报地址不可达时应回退到保留的手动地址，而不触发未授权的内嵌地址。
	mu.Lock()
	down[reported] = true
	mu.Unlock()
	if _, err := client.CheckConnection(reported, token, 500, true); err != nil || routes.endpoint != manual {
		t.Fatalf("failover did not preserve manual endpoint: active=%q err=%v", routes.endpoint, err)
	}

	// 活跃入口本身是手动地址时，RefreshRoutes 不能把手动地址吸收进电脑上报目录，同时应保留在本地候选集中。
	if refreshed := client.RefreshRoutes(reported, token, pin, rawCatalog, false); strings.Contains(refreshed, manual) {
		t.Fatalf("RefreshRoutes absorbed active manual endpoint into reported catalog: %s", refreshed)
	}
	if !strings.Contains(client.RefreshRoutes(reported, token, pin, rawCatalog, false), reported) {
		t.Fatal("RefreshRoutes lost reported endpoint when active route was manual")
	}

	// 支持 8 条电脑上报 + 手动地址（>8 且 <=16）同时进入本地探测/选路。
	many := []string{
		"https://10.0.0.1:7691", "https://10.0.0.2:7691", "https://10.0.0.3:7691",
		"https://10.0.0.4:7691", "https://10.0.0.5:7691", "https://10.0.0.6:7691",
		"https://10.0.0.7:7691", "https://10.0.0.8:7691", "https://10.0.0.9:7691",
	}
	if !validRoutes(many, pin) {
		t.Fatal("expected 9 local routes to be accepted")
	}
	if !validRoutes([]string{"http://100.64.0.10:7691", "http://100.64.0.11:7691"}, "") {
		t.Fatal("expected embedded-only routes without fingerprint to be accepted")
	}
	if validRoutes([]string{"https://192.168.1.8:7691"}, "") {
		t.Fatal("https route without fingerprint must be rejected")
	}
}

func TestProbeRoutesReturnsConnectionRoutesAndMergeCatalog(t *testing.T) {
	oldLAN := "https://192.168.1.8:7691"
	newLAN := "https://192.168.1.99:7691"
	pin, token := strings.Repeat("e", 64), strings.Repeat("b", 64)
	network := NewNetwork()
	encoded := network.probeRoutes(t.TempDir(), `["`+oldLAN+`"]`, pin, token, 500, func(ctx context.Context, endpoint string) (*Client, bool, error) {
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			body := `{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true,"connectionRoutes":{"endpoints":["` + newLAN + `","` + oldLAN + `"],"fingerprint":"` + pin + `"}}`
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body)), Header: make(http.Header)}, nil
		})}}, false, nil
	})
	var results []routeProbeResult
	if err := json.Unmarshal([]byte(encoded), &results); err != nil {
		t.Fatalf("invalid probe JSON %q: %v", encoded, err)
	}
	if len(results) != 1 || !results[0].OK || results[0].ConnectionRoutes == nil {
		t.Fatalf("expected connectionRoutes in probe result, got %+v", results)
	}
	if len(results[0].ConnectionRoutes.Endpoints) != 2 || results[0].ConnectionRoutes.Endpoints[0] != newLAN {
		t.Fatalf("unexpected probed catalog: %+v", results[0].ConnectionRoutes)
	}
	rawCatalog, _ := json.Marshal(results[0].ConnectionRoutes)
	merged := MergeRouteCatalog(string(rawCatalog), oldLAN, pin, false, true)
	if !strings.Contains(merged, newLAN) {
		t.Fatalf("expected merged catalog to include %s, got %q", newLAN, merged)
	}
	if MergeRouteCatalog(string(rawCatalog), oldLAN, strings.Repeat("1", 64), false, true) != "" {
		t.Fatal("MergeRouteCatalog must reject mismatched known fingerprint")
	}
}

func TestSelectDiscoveredRoutesSwitchesActiveAndRejectsPinned(t *testing.T) {
	staleLAN := "https://192.168.1.8:7691"
	discoveredLAN := "https://192.168.1.55:7691"
	cgnatHTTPS := "https://100.64.0.10:7691"
	pin, token := strings.Repeat("f", 64), strings.Repeat("a", 64)
	statusBody := `{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true,"connectionRoutes":{"endpoints":["` + discoveredLAN + `"],"fingerprint":"` + pin + `"}}`

	for _, good := range []string{"https://10.0.0.8:7691", "https://172.16.4.2:7691", discoveredLAN} {
		if !validLanDirectEndpoint(good) {
			t.Fatalf("validLanDirectEndpoint rejected RFC 1918 endpoint %q", good)
		}
	}
	for _, bad := range []string{cgnatHTTPS, "http://192.168.1.55:7691", "https://127.0.0.1:7691", "https://169.254.1.2:7691", "https://8.8.8.8:7691", "https://[fd00::1]:7691"} {
		if validLanDirectEndpoint(bad) {
			t.Fatalf("validLanDirectEndpoint accepted non-LAN endpoint %q", bad)
		}
	}

	var dialedNonLan atomic.Bool
	open := func(_ context.Context, endpoint string) (*Client, error) {
		if endpoint == cgnatHTTPS {
			dialedNonLan.Store(true)
		}
		return &Client{directEndpoint: endpoint, ctx: context.Background(), http: &http.Client{Transport: assetRoundTripFunc(func(*http.Request) (*http.Response, error) {
			if endpoint == discoveredLAN || endpoint == cgnatHTTPS {
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(statusBody)), Header: make(http.Header)}, nil
			}
			return nil, errors.New("offline")
		})}}, nil
	}

	routes := &remoteRoutes{endpoints: []string{staleLAN}, pin: pin, clients: make(map[string]*Client), probeToken: token, open: open}
	defer routes.close()
	client := &Client{routes: routes}
	if err := client.ConnectRoutes(); err == nil {
		t.Fatal("expected initial connect to stale LAN to fail")
	}
	// CGNAT HTTPS 必须被局域网 mDNS 发现边界拒绝，不能当作合法局域网发现候选拨号。
	if err := client.SelectDiscoveredRoutes(`["`+cgnatHTTPS+`"]`, 2000); err == nil {
		t.Fatal("SelectDiscoveredRoutes must reject CGNAT HTTPS endpoint")
	}
	if dialedNonLan.Load() {
		t.Fatal("SelectDiscoveredRoutes dialed rejected CGNAT HTTPS endpoint")
	}
	if err := client.SelectDiscoveredRoutes(`["`+cgnatHTTPS+`","`+discoveredLAN+`","http://100.64.0.10:7691"]`, 2000); err != nil {
		t.Fatalf("SelectDiscoveredRoutes failed: %v", err)
	}
	if dialedNonLan.Load() {
		t.Fatal("SelectDiscoveredRoutes dialed CGNAT HTTPS endpoint alongside RFC 1918 candidate")
	}
	if got := client.ActiveEndpoint(); got != discoveredLAN {
		t.Fatalf("got active endpoint %q, want %q", got, discoveredLAN)
	}
	// 原入口保持不变，且选路拿到的状态应由紧随其后的 /v1/status 直接复用。
	raw, err := client.Request(staleLAN, "/v1/status", "GET", token, "")
	if err != nil || !strings.Contains(raw, discoveredLAN) {
		t.Fatalf("expected cached status via original entry, got raw=%q err=%v", raw, err)
	}

	// 固定模式下必须拒绝通过发现地址静默切换。
	pinnedRoutes := &remoteRoutes{endpoints: []string{staleLAN}, pin: pin, pinned: true, clients: make(map[string]*Client), probeToken: token, open: open}
	defer pinnedRoutes.close()
	pinnedClient := &Client{routes: pinnedRoutes}
	if err := pinnedClient.SelectDiscoveredRoutes(`["`+discoveredLAN+`"]`, 2000); err == nil {
		t.Fatal("pinned route must reject SelectDiscoveredRoutes")
	}
}
