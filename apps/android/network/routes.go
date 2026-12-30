package androidnet

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"
)

const (
	maxProtocolRoutes = 8
	maxLocalRoutes    = 16
)

type remoteRoutes struct {
	mu           sync.Mutex
	ctx          context.Context
	cancel       context.CancelFunc
	endpoints    []string
	manual       []string
	entry        string
	pin          string
	open         func(context.Context, string) (*Client, error)
	active       *Client
	endpoint     string
	clients      map[string]*Client
	network      *Network
	ownedNetwork bool
	stateDir     string
	authKey      string
	closed       bool
	pinned       bool
	// 已配对设备恢复连接时，选路探测直接读取鉴权状态，结果留给首次状态请求复用。
	probeToken string
	probeRaw   string
}

// NewMultiClient 先探测路径再提交一次配对；原始 Key 不进入保存的连接资料。
// 传入已配对令牌时探测改为鉴权状态读取，避免连接时再重复核验一次。
func NewMultiClient(stateDir, rawEndpoints, fingerprint, authKey, token string) (*Client, error) {
	client, err := NewPendingMultiClient(stateDir, rawEndpoints, fingerprint, authKey, token)
	if err != nil {
		return nil, err
	}
	if err := client.ConnectRoutes(); err != nil {
		client.Close()
		return nil, err
	}
	return client, nil
}

// NewPendingMultiClient 先创建可关闭的连接句柄，让界面能取消正在进行的探测或入网。
func NewPendingMultiClient(stateDir, rawEndpoints, fingerprint, authKey, token string) (*Client, error) {
	return newPendingMultiClient(NewNetwork(), true, stateDir, rawEndpoints, fingerprint, authKey, token)
}

func (n *Network) NewPendingMultiClient(stateDir, rawEndpoints, fingerprint, token string) (*Client, error) {
	return newPendingMultiClient(n, false, stateDir, rawEndpoints, fingerprint, "", token)
}

func newPendingMultiClient(network *Network, owned bool, stateDir, rawEndpoints, fingerprint, authKey, token string) (*Client, error) {
	var endpoints []string
	if err := json.Unmarshal([]byte(rawEndpoints), &endpoints); len(rawEndpoints) > 4096 || err != nil || !validRoutes(endpoints, fingerprint) {
		return nil, errors.New("invalid connection routes")
	}
	routes := &remoteRoutes{endpoints: endpoints, pin: fingerprint, clients: make(map[string]*Client), probeToken: token,
		network: network, ownedNetwork: owned, stateDir: stateDir, authKey: authKey}
	if authKey != "" {
		if !authKeyPattern.MatchString(authKey) {
			return nil, errors.New("invalid enrollment key")
		}
		hasEmbedded := false
		for _, endpoint := range endpoints {
			if validEndpoint(endpoint) {
				hasEmbedded = true
			}
		}
		if !hasEmbedded {
			return nil, errors.New("missing embedded connection route")
		}
	}
	routes.ctx, routes.cancel = context.WithCancel(context.Background())

	return &Client{routes: routes}, nil
}

func (r *remoteRoutes) openRoute(ctx context.Context, endpoint, pin string) (*Client, error) {
	if r.open != nil {
		return r.open(ctx, endpoint)
	}
	if strings.HasPrefix(endpoint, "https:") {
		return NewDirectClient(endpoint, pin)
	}
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	client, err := r.network.start(ctx, r.stateDir, "", r.authKey)
	if err != nil {
		return nil, err
	}
	raw, err := client.waitStatus(ctx)
	var status struct{ State string }
	if err == nil && json.Unmarshal([]byte(raw), &status) == nil && status.State == "Running" {
		return client, nil
	}
	return nil, errors.New("Tailscale 入网未完成，请重新生成包含 Key 的配对码")
}

func (r *remoteRoutes) ownsClient(endpoint string) bool {
	return r.network == nil || !strings.HasPrefix(endpoint, "http:")
}

func (c *Client) ConnectRoutes() error {
	if c.routes == nil {
		return errors.New("not a multi-route connection")
	}
	c.routes.mu.Lock()
	defer c.routes.mu.Unlock()
	return c.routes.selectRoute()
}

func validRoutes(endpoints []string, fingerprint string) bool {
	if len(endpoints) == 0 || len(endpoints) > maxLocalRoutes {
		return false
	}
	seen := make(map[string]bool)
	for _, endpoint := range endpoints {
		if seen[endpoint] {
			return false
		}
		if validDirectEndpoint(endpoint) {
			if !hexCredential(fingerprint) {
				return false
			}
		} else if !validEndpoint(endpoint) {
			return false
		}
		seen[endpoint] = true
	}
	return true
}

type routeCatalog struct {
	Endpoints []string `json:"endpoints"`
	Pin       string   `json:"fingerprint"`
}

func updatedRoutes(raw, active, knownPin string, allowsEmbedded, preserveActiveInCatalog bool) (routeCatalog, bool) {
	var catalog routeCatalog
	if len(raw) > 4096 || json.Unmarshal([]byte(raw), &catalog) != nil || catalog.Endpoints == nil ||
		!hexCredential(catalog.Pin) || (knownPin != "" && catalog.Pin != knownPin) ||
		len(catalog.Endpoints) > maxProtocolRoutes ||
		(len(catalog.Endpoints) > 0 && !validRoutes(catalog.Endpoints, catalog.Pin)) ||
		!(validDirectEndpoint(active) || validEndpoint(active)) {
		return routeCatalog{}, false
	}
	routes := catalog.Endpoints[:0]
	activeListed := false
	for _, endpoint := range catalog.Endpoints {
		if allowsEmbedded || !validEndpoint(endpoint) {
			routes = append(routes, endpoint)
			activeListed = activeListed || active == endpoint
		}
	}
	if !activeListed && (preserveActiveInCatalog || len(routes) == 0) {
		if len(routes) == maxProtocolRoutes {
			routes = routes[:maxProtocolRoutes-1]
		}
		routes = append(routes, active)
	}
	catalog.Endpoints = routes
	return catalog, true
}

// SetManualEndpoints 记录用户手动添加的合法候选地址，使动态刷新电脑地址快照时不丢弃手动线路。
func (c *Client) SetManualEndpoints(raw string, allowsEmbedded bool) {
	if c.routes == nil {
		return
	}
	c.routes.mu.Lock()
	defer c.routes.mu.Unlock()
	if c.routes.closed {
		return
	}
	var parsed []string
	if len(raw) > 0 && len(raw) <= 4096 {
		_ = json.Unmarshal([]byte(raw), &parsed)
	}
	var kept []string
	seen := make(map[string]bool)
	for _, ep := range parsed {
		if seen[ep] {
			continue
		}
		allowed := (validDirectEndpoint(ep) && hexCredential(c.routes.pin)) || (validEndpoint(ep) && allowsEmbedded)
		if allowed {
			seen[ep] = true
			kept = append(kept, ep)
			if len(kept) == maxProtocolRoutes {
				break
			}
		}
	}
	oldManual := c.routes.manual
	c.routes.manual = kept
	if !c.routes.pinned {
		// 先移除不再属于新手动集合的旧手动地址（保留原入口及电脑上报地址），再补齐新增手动地址。
		keptSet := make(map[string]bool, len(kept))
		for _, ep := range kept {
			keptSet[ep] = true
		}
		removedSet := make(map[string]bool)
		for _, ep := range oldManual {
			if !keptSet[ep] {
				removedSet[ep] = true
			}
		}
		merged := make([]string, 0, len(c.routes.endpoints)+len(kept))
		present := make(map[string]bool)
		for _, ep := range c.routes.endpoints {
			if removedSet[ep] && ep != c.routes.endpoint {
				continue
			}
			if !present[ep] {
				present[ep] = true
				merged = append(merged, ep)
			}
		}
		for _, ep := range kept {
			if !present[ep] && len(merged) < maxLocalRoutes {
				present[ep] = true
				merged = append(merged, ep)
			}
		}
		if len(merged) > 0 {
			c.routes.endpoints = merged
		}
		for address, client := range c.routes.clients {
			if !slices.Contains(c.routes.endpoints, address) {
				delete(c.routes.clients, address)
				if c.routes.ownsClient(address) && client != c.routes.active {
					client.Close()
				}
			}
		}
	}
}

// PinRoute 将当前候选列表锁死为严格固定模式，后续 RefreshRoutes 只更新返回目录而不扩充重试候选。
func (c *Client) PinRoute() {
	if c.routes == nil {
		return
	}
	c.routes.mu.Lock()
	c.routes.pinned = true
	c.routes.mu.Unlock()
}

// routeProbeResult 是逐条探测候选地址的内部 JSON 载体（保持未导出避免 gomobile 绑定未导出指针字段）。
type routeProbeResult struct {
	Endpoint         string        `json:"endpoint"`
	OK               bool          `json:"ok"`
	LatencyMs        int64         `json:"latencyMs"`
	ConnectMs        *int64        `json:"connectMs,omitempty"`
	Error            string        `json:"error"`
	ConnectionRoutes *routeCatalog `json:"connectionRoutes,omitempty"`
}

// MergeRouteCatalog 按协议规则校验并合并已通过鉴权的电脑地址目录，供离线探测刷新复用。
func MergeRouteCatalog(raw, active, knownPin string, allowsEmbedded, preserveActiveInCatalog bool) string {
	catalog, ok := updatedRoutes(raw, active, knownPin, allowsEmbedded, preserveActiveInCatalog)
	if !ok {
		return ""
	}
	data, err := json.Marshal(catalog)
	if err != nil {
		return ""
	}
	return string(data)
}

// ProbeRoutes 并发只读探测全部候选地址（不会启动新内嵌节点，也不影响当前网页连接）。
func (n *Network) ProbeRoutes(stateDir, rawEndpoints, fingerprint, token string, timeoutMillis int64) string {
	return n.probeRoutes(stateDir, rawEndpoints, fingerprint, token, timeoutMillis, nil)
}

func (n *Network) probeRoutes(stateDir, rawEndpoints, fingerprint, token string, timeoutMillis int64, open func(context.Context, string) (*Client, bool, error)) string {
	var endpoints []string
	if len(rawEndpoints) > 4096 || json.Unmarshal([]byte(rawEndpoints), &endpoints) != nil || len(endpoints) == 0 || len(endpoints) > maxLocalRoutes+1 || !hexCredential(token) {
		return "[]"
	}
	if timeoutMillis <= 0 {
		timeoutMillis = 8000
	} else if timeoutMillis > 12000 {
		timeoutMillis = 12000
	}
	timeout := time.Duration(timeoutMillis) * time.Millisecond
	results := make([]routeProbeResult, len(endpoints))
	var wg sync.WaitGroup
	for i, ep := range endpoints {
		wg.Add(1)
		go func(idx int, address string) {
			defer wg.Done()
			results[idx] = probeSingleRoute(n, stateDir, address, fingerprint, token, timeout, open)
		}(i, ep)
	}
	wg.Wait()
	encoded, err := json.Marshal(results)
	if err != nil {
		return "[]"
	}
	return string(encoded)
}

func probeSingleRoute(n *Network, stateDir, endpoint, fingerprint, token string, timeout time.Duration, open func(context.Context, string) (*Client, bool, error)) routeProbeResult {
	res := routeProbeResult{Endpoint: endpoint}
	isEmbedded := validEndpoint(endpoint)
	isDirect := validDirectEndpoint(endpoint)
	if !isEmbedded && !isDirect {
		res.Error = "地址无效"
		return res
	}
	if isDirect && !hexCredential(fingerprint) {
		res.Error = "缺少证书指纹"
		return res
	}
	// 首拍包含冷建连与握手，次拍在同一连接上测热请求 RTT；总上限预留 4s 复用复测窗口。
	totalBudget := timeout + 4*time.Second
	if totalBudget > 12*time.Second {
		totalBudget = 12 * time.Second
	}
	ctx, cancel := context.WithTimeout(context.WithValue(context.Background(), connectionCheckKey{}, true), totalBudget)
	defer cancel()
	var client *Client
	var owned bool
	var err error
	if open != nil {
		client, owned, err = open(ctx, endpoint)
		if err != nil {
			res.Error = probeErrorMessage(ctx, err)
			return res
		}
	} else if isDirect {
		client, err = NewDirectClient(endpoint, fingerprint)
		if err != nil {
			res.Error = "无法建立探测"
			return res
		}
		owned = true
	} else {
		if n == nil {
			res.Error = "内嵌网络未启动"
			return res
		}
		n.mu.Lock()
		if !n.closed && n.client != nil && n.directory == stateDir {
			client = n.client
		}
		n.mu.Unlock()
		if client == nil {
			res.Error = "内嵌网络未启动"
			return res
		}
		rawStatus, statusErr := client.statusContext(ctx)
		if statusErr != nil {
			res.Error = "内嵌网络未就绪"
			return res
		}
		var status struct {
			State    string `json:"state"`
			LoginURL string `json:"loginURL"`
		}
		if json.Unmarshal([]byte(rawStatus), &status) != nil || status.State != "Running" {
			switch status.State {
			case "NeedsLogin":
				res.Error = "等待网络登录"
			case "NeedsMachineAuth":
				res.Error = "等待管理员批准"
			default:
				res.Error = "内嵌网络未就绪"
			}
			return res
		}
	}
	if owned {
		defer client.Close()
	}
	firstCtx, firstCancel := context.WithTimeout(ctx, timeout)
	defer firstCancel()
	started := time.Now()
	raw, err := client.requestContext(firstCtx, endpoint, "/v1/status", "GET", token, "")
	if err != nil {
		res.Error = probeErrorMessage(firstCtx, err)
		return res
	}
	catalog, reason := validateProbeStatus(raw)
	if reason != "" {
		res.Error = reason
		return res
	}
	firstMs := time.Since(started).Milliseconds()
	res.OK = true
	res.ConnectionRoutes = catalog
	warmCtx, warmCancel := context.WithTimeout(ctx, 4*time.Second)
	defer warmCancel()
	warmStarted := time.Now()
	if warmRaw, warmErr := client.requestContext(warmCtx, endpoint, "/v1/status", "GET", token, ""); warmErr == nil {
		if warmCatalog, warmReason := validateProbeStatus(warmRaw); warmReason == "" {
			res.LatencyMs = time.Since(warmStarted).Milliseconds()
			res.ConnectMs = &firstMs
			if warmCatalog != nil {
				res.ConnectionRoutes = warmCatalog
			}
			return res
		}
	}
	res.LatencyMs = firstMs
	return res
}

func validateProbeStatus(raw string) (*routeCatalog, string) {
	var envelope struct {
		Status int    `json:"status"`
		Body   string `json:"body"`
	}
	var reply struct {
		Product          string        `json:"product"`
		Protocol         int           `json:"protocol"`
		Scope            string        `json:"scope"`
		Online           bool          `json:"online"`
		ConnectionRoutes *routeCatalog `json:"connectionRoutes"`
	}
	if json.Unmarshal([]byte(raw), &envelope) != nil {
		return nil, "响应不兼容"
	}
	if envelope.Status == 401 {
		return nil, "未授权"
	}
	if envelope.Status < 200 || envelope.Status >= 300 {
		return nil, fmt.Sprintf("HTTP %d", envelope.Status)
	}
	if json.Unmarshal([]byte(envelope.Body), &reply) != nil || reply.Product != "WeQ Remote" || reply.Protocol != 1 || reply.Scope != "status:read" || !reply.Online {
		return nil, "响应不兼容"
	}
	var validCatalog *routeCatalog
	if reply.ConnectionRoutes != nil && reply.ConnectionRoutes.Endpoints != nil &&
		hexCredential(reply.ConnectionRoutes.Pin) &&
		len(reply.ConnectionRoutes.Endpoints) <= maxProtocolRoutes &&
		(len(reply.ConnectionRoutes.Endpoints) == 0 || validRoutes(reply.ConnectionRoutes.Endpoints, reply.ConnectionRoutes.Pin)) {
		validCatalog = reply.ConnectionRoutes
	}
	return validCatalog, ""
}

func probeErrorMessage(ctx context.Context, err error) string {
	if errors.Is(err, errPinnedCertificate) {
		return "证书不匹配"
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) || errors.Is(err, context.DeadlineExceeded) {
		return "超时"
	}
	return "不可达"
}

// RefreshRoutes 应用已通过鉴权的状态响应。调用方的原始入口保持有效，供网页网关与状态请求使用。
func (c *Client) RefreshRoutes(endpoint, token, pin, raw string, allowsEmbedded bool) string {
	preserveActiveInCatalog := true
	if r := c.routes; r != nil {
		r.mu.Lock()
		defer r.mu.Unlock()
		if r.closed || endpoint != r.entry || r.active == nil {
			return ""
		}
		endpoint, pin = r.endpoint, r.pin
		if slices.Contains(r.manual, endpoint) {
			preserveActiveInCatalog = false
		}
		if hexCredential(token) {
			r.probeToken = token
		}
	}
	catalog, ok := updatedRoutes(raw, endpoint, pin, allowsEmbedded, preserveActiveInCatalog)
	if !ok {
		return ""
	}
	if r := c.routes; r != nil {
		r.pin = catalog.Pin
		if !r.pinned {
			merged := append([]string(nil), catalog.Endpoints...)
			for _, ep := range r.manual {
				if !slices.Contains(merged, ep) && (allowsEmbedded || !validEndpoint(ep)) && len(merged) < maxLocalRoutes {
					merged = append(merged, ep)
				}
			}
			if !slices.Contains(merged, endpoint) && len(merged) < maxLocalRoutes {
				merged = append(merged, endpoint)
			}
			r.endpoints = merged
			for address, client := range r.clients {
				if !slices.Contains(r.endpoints, address) {
					delete(r.clients, address)
					if r.ownsClient(address) && client != r.active {
						client.Close()
					}
				}
			}
		}
	}
	data, _ := json.Marshal(catalog)
	return string(data)
}

// validLanDirectEndpoint 严格限制为 RFC 1918 私网 IPv4 HTTPS 地址，排除 CGNAT、环回、链路本地与公网地址。
func validLanDirectEndpoint(endpoint string) bool {
	if !validDirectEndpoint(endpoint) {
		return false
	}
	u, err := url.Parse(endpoint)
	if err != nil {
		return false
	}
	ip, err := netip.ParseAddr(u.Hostname())
	return err == nil && ip.Is4() && ip.IsPrivate()
}

// SelectDiscoveredRoutes 在自动选路模式下验证局域网 mDNS 发现的新私网 HTTPS 地址并切换活跃线路。
// 固定模式（pinned）与缺少证书指纹/令牌的配对一律拒绝；原入口 r.entry 保持不变以兼容已挂载网页网关。
func (c *Client) SelectDiscoveredRoutes(rawEndpoints string, timeoutMillis int64) error {
	if c.routes == nil {
		return errors.New("unsupported connection")
	}
	var parsed []string
	if len(rawEndpoints) == 0 || len(rawEndpoints) > 4096 || json.Unmarshal([]byte(rawEndpoints), &parsed) != nil {
		return errors.New("invalid discovered endpoints")
	}
	r := c.routes
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		return errors.New("connection closed")
	}
	if r.pinned {
		return errors.New("route is pinned")
	}
	if !hexCredential(r.pin) || !hexCredential(r.probeToken) {
		return errors.New("missing fingerprint or token")
	}
	var candidates []string
	seen := make(map[string]bool)
	for _, ep := range parsed {
		if seen[ep] || !validLanDirectEndpoint(ep) {
			continue
		}
		seen[ep] = true
		candidates = append(candidates, ep)
		if len(candidates) == maxProtocolRoutes {
			break
		}
	}
	if len(candidates) == 0 {
		return errors.New("no valid discovered endpoints")
	}
	parent := r.ctx
	if parent == nil {
		parent = context.Background()
	}
	if timeoutMillis <= 0 {
		timeoutMillis = 8000
	} else if timeoutMillis > 15000 {
		timeoutMillis = 15000
	}
	ctx, cancel := context.WithTimeout(parent, time.Duration(timeoutMillis)*time.Millisecond)
	defer cancel()
	if err := r.selectRouteEndpoints(ctx, candidates); err != nil {
		return err
	}
	if !slices.Contains(r.endpoints, r.endpoint) {
		if len(r.endpoints) >= maxLocalRoutes {
			r.endpoints = append(r.endpoints[:maxLocalRoutes-1], r.endpoint)
		} else {
			r.endpoints = append(r.endpoints, r.endpoint)
		}
	}
	return nil
}

func (r *remoteRoutes) selectRoute() error {
	parent := r.ctx
	if parent == nil {
		parent = context.Background()
	}
	return r.selectRouteContext(parent)
}

func (r *remoteRoutes) selectRouteContext(parent context.Context) error {
	return r.selectRouteEndpoints(parent, r.endpoints)
}

func (r *remoteRoutes) selectRouteEndpoints(parent context.Context, targetEndpoints []string) error {
	if r.closed {
		return errors.New("connection closed")
	}
	if len(targetEndpoints) == 0 {
		return errors.New("无法连接电脑，请检查局域网或 Tailscale 连接")
	}
	if r.entry == "" && len(r.endpoints) > 0 {
		r.entry = r.endpoints[0]
	}
	type candidate struct {
		endpoint string
		client   *Client
		delay    time.Duration
		opened   bool
	}
	type outcome struct {
		candidate
		err      error
		fatal    bool
		probeRaw string
	}
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	var workers [][]candidate
	var embedded []candidate
	var lanDelay, systemDelay time.Duration
	for _, endpoint := range targetEndpoints {
		entry := candidate{endpoint: endpoint, client: r.clients[endpoint]}
		if strings.HasPrefix(endpoint, "http:") {
			embedded = append(embedded, entry)
		} else {
			address, _ := url.Parse(endpoint)
			if strings.HasPrefix(address.Hostname(), "100.") {
				entry.delay, systemDelay = systemDelay, systemDelay+150*time.Millisecond
			} else {
				entry.delay, lanDelay = lanDelay, lanDelay+150*time.Millisecond
			}
			workers = append(workers, []candidate{entry})
		}
	}
	if len(embedded) > 0 {
		workers = append(workers, embedded)
	}
	pin, probeToken := r.pin, r.probeToken
	results := make(chan outcome, len(targetEndpoints))
	var pending sync.WaitGroup
	// 各种连接方式同时启动；同类 HTTPS 备用地址错峰，内嵌路径共用一个 worker。
	for _, worker := range workers {
		pending.Add(1)
		go func(entries []candidate) {
			defer pending.Done()
			if delay := entries[0].delay; delay > 0 {
				select {
				case <-ctx.Done():
					return
				case <-time.After(delay):
				}
			}
			for _, entry := range entries {
				if ctx.Err() != nil {
					return
				}
				var err error
				if entry.client == nil {
					entry.client, err = r.openRoute(ctx, entry.endpoint, pin)
					entry.opened = entry.client != nil
					if err != nil {
						results <- outcome{candidate: entry, err: err}
						continue
					}
				}
				// 已配对设备用鉴权状态探测；未批准的设备只能读 hello。
				path, token := "/v1/hello", ""
				if probeToken != "" {
					path, token = "/v1/status", probeToken
				}
				raw, err := entry.client.requestContext(ctx, entry.endpoint, path, "GET", token, "")
				if err != nil {
					var failure *remoteTransportError
					fatal := !errors.Is(err, errPinnedCertificate) && !(errors.As(err, &failure) && failure.retry)
					results <- outcome{candidate: entry, err: err, fatal: fatal}
					if fatal {
						return
					}
					continue
				}
				var response struct {
					Status int
					Body   string
				}
				var reply struct {
					Product  string
					Protocol int
					Scope    string
					Online   bool
				}
				if json.Unmarshal([]byte(raw), &response) != nil {
					results <- outcome{candidate: entry, err: errors.New("电脑返回了不兼容的数据"), fatal: true}
					return
				}
				if response.Status == 401 {
					results <- outcome{candidate: entry, err: errors.New("设备未授权或授权已被撤销，请重新配对"), fatal: true}
					return
				}
				if response.Status != 200 || json.Unmarshal([]byte(response.Body), &reply) != nil || reply.Product != "WeQ Remote" || reply.Protocol != 1 {
					results <- outcome{candidate: entry, err: errors.New("电脑返回了不兼容的数据"), fatal: true}
					return
				}
				probeRaw := ""
				if path == "/v1/status" {
					if reply.Scope != "status:read" || !reply.Online {
						results <- outcome{candidate: entry, err: errors.New("电脑返回了不兼容的数据"), fatal: true}
						return
					}
					// 选路成功的这次状态读取就是本次连接的核验，留给首次状态请求直接使用。
					probeRaw = raw
				}
				results <- outcome{candidate: entry, probeRaw: probeRaw}
				return
			}
		}(worker)
	}
	go func() { pending.Wait(); close(results) }()
	discard := func(entry candidate) {
		if entry.opened && r.ownsClient(entry.endpoint) {
			entry.client.Close()
		}
	}
	finish := func() {
		cancel()
		go func() {
			for pending := range results {
				discard(pending.candidate)
			}
		}()
	}
	failure := errors.New("无法连接电脑，请检查局域网或 Tailscale 连接")
	for result := range results {
		if result.err != nil {
			discard(result.candidate)
			if result.fatal {
				finish()
				return result.err
			}
			if errors.Is(result.err, errPinnedCertificate) {
				failure = result.err
			}
			continue
		}
		finish()
		if r.active != nil && r.active != result.client {
			r.active.CloseWeb()
		}
		r.clients[result.endpoint] = result.client
		r.active, r.endpoint, r.probeRaw = result.client, result.endpoint, result.probeRaw
		return nil
	}
	return failure
}

func (r *remoteRoutes) checkConnection(ctx context.Context, endpoint, token string, recoverRoutes bool) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || endpoint != r.entry || r.active == nil {
		return "", errors.New("invalid connection")
	}
	if recoverRoutes {
		if err := r.selectRouteContext(ctx); err != nil {
			return "", err
		}
	}
	if cached, ok := r.takeProbe("/v1/status", "GET"); ok {
		return cached, nil
	}
	return r.active.requestContext(ctx, r.endpoint, "/v1/status", "GET", token, "")
}

func (r *remoteRoutes) request(endpoint, path, method, token, body string) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || endpoint != r.entry || r.active == nil {
		return "", errors.New("invalid connection")
	}
	if cached, ok := r.takeProbe(path, method); ok {
		return cached, nil
	}
	parent := r.ctx
	if parent == nil {
		parent = context.Background()
	}
	result, err := r.active.requestContext(parent, r.endpoint, path, method, token, body)
	// POST 可能已到达电脑，不能在另一条路径重发消费一次性邀请。
	var failure *remoteTransportError
	if err != nil && method == "GET" && (errors.Is(err, errPinnedCertificate) || (errors.As(err, &failure) && failure.retry)) {
		if err = r.selectRoute(); err == nil {
			if cached, ok := r.takeProbe(path, method); ok {
				return cached, nil
			}
			return r.active.requestContext(parent, r.endpoint, path, method, token, body)
		}
	}
	return result, err
}

// takeProbe 只把选路时已取得的鉴权状态交给紧随其后的首次状态读取；其他请求立即作废这份缓存。
func (r *remoteRoutes) takeProbe(path, method string) (string, bool) {
	if r.probeRaw == "" {
		return "", false
	}
	cached := r.probeRaw
	r.probeRaw = ""
	if method == "GET" && path == "/v1/status" {
		return cached, true
	}
	return "", false
}

func (r *remoteRoutes) openWeb(endpoint, token, secret string) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || endpoint != r.entry || r.active == nil {
		return "", errors.New("invalid connection")
	}
	return r.active.OpenWeb(r.endpoint, token, secret)
}

func (r *remoteRoutes) closeWeb() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, client := range r.clients {
		client.CloseWeb()
	}
}

func (r *remoteRoutes) status() (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || r.active == nil {
		return "", errors.New("connection closed")
	}
	return `{"state":"Running","loginURL":""}`, nil
}

func (r *remoteRoutes) close() {
	if r.cancel != nil {
		r.cancel()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.closed = true
	for endpoint, client := range r.clients {
		if r.ownsClient(endpoint) {
			client.Close()
		}
	}
	if r.ownedNetwork {
		r.network.Close()
	}
	r.clients = nil
	r.active = nil
}
