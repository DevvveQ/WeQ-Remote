import Foundation
import Network
import dnssd

/// iOS 原生 Bonjour 按需发现器：仅在自动选路失败或用户刷新地址时短暂扫描，不常驻后台。
/// 用 NWBrowser 配合系统本地网络权限与 TXT 过滤，仅对命中目标指纹标识的服务通过 dnssd
/// 无建连解析其端口与私网 IPv4 地址；最终连接仍须通过 TLS 证书指纹钉扎与 Bearer 鉴权。
enum LanDiscoveryBrowser {
    fileprivate static let settleDelayNanoseconds: UInt64 = 350_000_000
    fileprivate static let maxCollectedEndpoints = LanDiscovery.maxCandidates * 2

    static func discover(fingerprint: String, timeout: TimeInterval = LanDiscovery.defaultTimeout) async -> LanDiscoveryResult {
        guard let expectedID = LanDiscovery.discoveryID(for: fingerprint) else { return .empty }
        let budget = min(max(timeout, 0.5), 8.0)
        let session = DiscoverySession(expectedID: expectedID, timeout: budget)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                session.start { result in
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            session.cancel()
        }
    }
}

private final class DiscoverySession: @unchecked Sendable {
    private final class ResolveContext: @unchecked Sendable {
        weak var session: DiscoverySession?
        let interfaceIndex: UInt32
        var serviceRef: DNSServiceRef?
        init(session: DiscoverySession, interfaceIndex: UInt32) {
            self.session = session
            self.interfaceIndex = interfaceIndex
        }
    }

    private final class AddrInfoContext: @unchecked Sendable {
        weak var session: DiscoverySession?
        let port: UInt16
        var serviceRef: DNSServiceRef?
        init(session: DiscoverySession, port: UInt16) {
            self.session = session
            self.port = port
        }
    }

    private let expectedID: String
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "io.github.weqdevs.remote.lan-discovery")

    private var browser: NWBrowser?
    private var completion: ((LanDiscoveryResult) -> Void)?
    private var finished = false
    private var permissionDenied = false
    private var seenResolveKeys = Set<String>()
    private var seenAddrKeys = Set<String>()
    private var discovered: [URL] = []
    private var discoveredSet = Set<URL>()
    private var resolveContexts: [ResolveContext] = []
    private var addrContexts: [AddrInfoContext] = []
    private var deadlineWork: DispatchWorkItem?
    private var settleWork: DispatchWorkItem?

    init(expectedID: String, timeout: TimeInterval) {
        self.expectedID = expectedID
        self.timeout = timeout
    }

    func start(completion: @escaping (LanDiscoveryResult) -> Void) {
        queue.async { [self] in
            guard !finished else {
                completion(.empty)
                return
            }
            self.completion = completion
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: LanDiscovery.serviceType, domain: "local.")
            let params = NWParameters.tcp
            params.includePeerToPeer = false
            let browser = NWBrowser(for: descriptor, using: params)
            self.browser = browser

            browser.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .failed, .cancelled:
                    self.finishOnQueue()
                case .waiting(let error):
                    // 本地网络权限被拒时系统会进入 waiting(-65570)，立即结束以免每次重连空等超时。
                    if case .dns(let code) = error,
                       code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
                        self.permissionDenied = true
                        self.finishOnQueue()
                    }
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                self?.handleBrowseResults(results)
            }
            browser.start(queue: queue)

            let deadline = DispatchWorkItem { [weak self] in
                self?.finishOnQueue()
            }
            self.deadlineWork = deadline
            queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
        }
    }

    func cancel() {
        queue.async { [self] in
            finishOnQueue()
        }
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        guard !finished else { return }
        for result in results {
            guard case .bonjour(let txtRecord) = result.metadata,
                  LanDiscovery.matchesRecord(expectedID: expectedID, txtRecord: txtRecord.dictionary),
                  case .service(let name, let type, let domain, let interface) = result.endpoint else {
                continue
            }
            let interfaceIndices = LanDiscovery.resolveInterfaceIndices(
                endpointInterfaceIndex: interface.map { UInt32($0.index) },
                resultInterfaceIndices: result.interfaces.map { UInt32($0.index) },
                anyInterfaceIndex: UInt32(kDNSServiceInterfaceIndexAny)
            )
            for ifaceIndex in interfaceIndices {
                let key = "\(name)|\(type)|\(domain)|\(ifaceIndex)"
                guard seenResolveKeys.insert(key).inserted else { continue }
                resolveService(name: name, type: type, domain: domain, interfaceIndex: ifaceIndex)
            }
        }
    }

    private func resolveService(name: String, type: String, domain: String, interfaceIndex: UInt32) {
        let context = ResolveContext(session: self, interfaceIndex: interfaceIndex)
        resolveContexts.append(context)
        let pointer = Unmanaged.passUnretained(context).toOpaque()
        var ref: DNSServiceRef?
        let status = DNSServiceResolve(
            &ref,
            0,
            interfaceIndex,
            name,
            type,
            domain,
            { _, flags, ifaceIndex, errorCode, _, hosttarget, portNetworkOrder, _, _, rawCtx in
                guard errorCode == kDNSServiceErr_NoError,
                      let rawCtx,
                      let hosttarget else { return }
                let ctx = Unmanaged<ResolveContext>.fromOpaque(rawCtx).takeUnretainedValue()
                guard let session = ctx.session, !session.finished else { return }
                let host = String(cString: hosttarget)
                let port = UInt16(bigEndian: portNetworkOrder)
                session.resolveHost(host, port: port, interfaceIndex: ifaceIndex)
                // 严禁在 dnssd 回调内同步调用 DNSServiceRefDeallocate（会触发 UAF）。
                // 仅当绑定了具体网卡且无 MoreComing 时延后释放；Any 网卡保留至会话结束以免漏收后续网卡。
                let moreComing = (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) != 0
                if !moreComing && ctx.interfaceIndex != UInt32(kDNSServiceInterfaceIndexAny) {
                    session.deferDeallocate(ctx)
                }
            },
            pointer
        )
        guard status == kDNSServiceErr_NoError, let ref else { return }
        context.serviceRef = ref
        if DNSServiceSetDispatchQueue(ref, queue) != kDNSServiceErr_NoError {
            context.serviceRef = nil
            DNSServiceRefDeallocate(ref)
        }
    }

    private func resolveHost(_ host: String, port: UInt16, interfaceIndex: UInt32) {
        guard !finished, port >= 1 else { return }
        let addrKey = "\(host.lowercased())|\(port)|\(interfaceIndex)"
        guard seenAddrKeys.insert(addrKey).inserted else { return }
        let context = AddrInfoContext(session: self, port: port)
        addrContexts.append(context)
        let pointer = Unmanaged.passUnretained(context).toOpaque()
        var ref: DNSServiceRef?
        let status = DNSServiceGetAddrInfo(
            &ref,
            0,
            interfaceIndex,
            DNSServiceProtocol(kDNSServiceProtocol_IPv4),
            host,
            { _, flags, _, errorCode, _, address, _, rawCtx in
                guard errorCode == kDNSServiceErr_NoError,
                      (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0,
                      let rawCtx,
                      let address else { return }
                let ctx = Unmanaged<AddrInfoContext>.fromOpaque(rawCtx).takeUnretainedValue()
                guard let session = ctx.session, !session.finished else { return }
                if address.pointee.sa_family == sa_family_t(AF_INET) {
                    var sin = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ip = String(cString: buffer)
                        if let url = LanDiscovery.normalizeDiscoveredEndpoint(host: ip, port: ctx.port) {
                            session.recordMatch(url)
                        }
                    }
                }
                // 严禁在 dnssd 回调内同步调用 DNSServiceRefDeallocate（会触发 UAF）。
                if (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) == 0 {
                    session.deferDeallocate(ctx)
                }
            },
            pointer
        )
        guard status == kDNSServiceErr_NoError, let ref else { return }
        context.serviceRef = ref
        if DNSServiceSetDispatchQueue(ref, queue) != kDNSServiceErr_NoError {
            context.serviceRef = nil
            DNSServiceRefDeallocate(ref)
        }
    }

    private func deferDeallocate(_ context: ResolveContext) {
        queue.async { [context] in
            if let ref = context.serviceRef {
                context.serviceRef = nil
                DNSServiceRefDeallocate(ref)
            }
        }
    }

    private func deferDeallocate(_ context: AddrInfoContext) {
        queue.async { [context] in
            if let ref = context.serviceRef {
                context.serviceRef = nil
                DNSServiceRefDeallocate(ref)
            }
        }
    }

    private func recordMatch(_ url: URL) {
        guard !finished else { return }
        if discovered.count < LanDiscoveryBrowser.maxCollectedEndpoints,
           discoveredSet.insert(url).inserted {
            discovered.append(url)
        }
        // 首个命中后再给短宽限期，收齐同台电脑多网卡 IPv4 记录。
        if settleWork == nil {
            let work = DispatchWorkItem { [weak self] in
                self?.finishOnQueue()
            }
            settleWork = work
            queue.asyncAfter(
                deadline: .now() + .nanoseconds(Int(LanDiscoveryBrowser.settleDelayNanoseconds)),
                execute: work
            )
        }
    }

    private func finishOnQueue() {
        guard !finished else { return }
        finished = true
        deadlineWork?.cancel()
        deadlineWork = nil
        settleWork?.cancel()
        settleWork = nil

        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil

        for ctx in resolveContexts {
            if let ref = ctx.serviceRef {
                ctx.serviceRef = nil
                DNSServiceRefDeallocate(ref)
            }
        }
        resolveContexts.removeAll()

        for ctx in addrContexts {
            if let ref = ctx.serviceRef {
                ctx.serviceRef = nil
                DNSServiceRefDeallocate(ref)
            }
        }
        addrContexts.removeAll()

        let result = LanDiscoveryResult(urls: discovered, permissionDenied: permissionDenied)
        let cb = completion
        completion = nil
        cb?(result)
    }
}
