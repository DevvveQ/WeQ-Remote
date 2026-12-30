import AVFoundation
import PhotosUI
import SwiftUI
import VisionKit
import WebKit

@main
struct WeQRemoteApp: App {
    @StateObject private var network: EmbeddedNetwork
    @StateObject private var model: RemoteModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let network = EmbeddedNetwork()
        _network = StateObject(wrappedValue: network)
        _model = StateObject(wrappedValue: RemoteModel(network: network))
    }

    var body: some Scene {
        WindowGroup {
            RemoteView(model: model, network: network)
                .task {
                    #if DEBUG && targetEnvironment(simulator)
                    await WebSmoke.run(model: model, network: network)
                    #endif
                }
                .onOpenURL { url in model.invitationText = url.absoluteString; Task { await model.pair() } }
                .task(id: scenePhase) {
                    if scenePhase == .active { await model.monitorConnectionHealth() }
                }
                .task(id: scenePhase) {
                    guard !Task.isCancelled else { return }
                    if scenePhase == .background {
                        model.suspend()
                    } else if scenePhase == .active {
                        model.resumePairing()
                        if model.webReady {
                            do { try await Task.sleep(for: .seconds(model.connectionCheckInterval)) } catch { return }
                        }
                        while !Task.isCancelled {
                            if !model.testMode && EmbeddedNetwork.integrationControl == nil && !ProcessInfo.processInfo.arguments.contains("--remote-web-smoke-test") { await model.reconnect() }
                            if model.error != nil && !model.rememberedComputer && model.webSession == nil { return }
                            do { try await Task.sleep(for: .seconds(model.webReady ? model.connectionCheckInterval : model.connected ? 15 : 5)) } catch { return }
                        }
                    }
                }
        }
    }
}

struct RemoteView: View {
    @ObservedObject var model: RemoteModel
    @ObservedObject var network: EmbeddedNetwork
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanning = false
    @State private var scannerUpdatesConnection = false
    @State private var cameraError = false
    @State private var photoPickerPresented = false
    @State private var photoUpdatesConnection = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var scannerPickedPhoto: PhotosPickerItem?
    @State private var decodingPhotoQR = false
    @State private var photoDecodeTask: Task<Void, Never>?
    @State private var scannerPhotoError: String?
    @State private var showingAddRoute = false
    @State private var newRouteText = ""
    @State private var newRouteError: String?
    @State private var deletingComputer: SavedConnection?
    @State private var renamingComputer: SavedConnection?
    @State private var renameText = ""
    @State private var renameFailed = false
    @State private var confirmingCredentialReset = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var pairingTask: Task<Void, Never>?
    private let heroMarkHeight: CGFloat = 150
    private var themeRGB: RemoteThemeAccent.RGB { .init(hex: model.themeAccent, dark: colorScheme == .dark) }
    private var actionFill: Color { color(themeRGB) }
    private var actionInk: Color { themeRGB.usesDarkInk ? .black : .white }
    private var accent: Color {
        let dark = colorScheme == .dark
        return color(themeRGB.readable(on: .init(dark ? 0x242628 : 0xf5f7f7), dark: dark))
    }

    private func color(_ rgb: RemoteThemeAccent.RGB) -> Color { Color(red: rgb.red, green: rgb.green, blue: rgb.blue) }

    private var loadingStage: String? {
        if model.failure?.kind.retriesWeb == true { return nil }
        if model.webSession != nil, !model.webReady { return model.webLoadingStage }
        if model.code != nil { return "等待电脑确认" }
        if model.busy {
            if model.discoveringLan { return "正在局域网查找电脑…" }
            return model.paired ? "正在验证电脑授权" : "正在连接电脑"
        }
        return nil
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private var hasWebRecovery: Bool {
        model.openingCachedWeb || model.webSession != nil || model.failure?.kind.retriesWeb == true
    }

    private var showsWebPage: Bool { model.webReady }

    private var showsNativeMenu: Bool { hasWebRecovery && !(showsWebPage && model.webMenuReady) }

    private var effectiveDark: Bool {
        if model.webSession != nil, let mode = model.webThemeMode {
            return mode == "dark"
        }
        return colorScheme == .dark
    }

    private var webBackdrop: Color {
        effectiveDark
            ? Color(red: 18.0 / 255.0, green: 20.0 / 255.0, blue: 22.0 / 255.0)
            : Color(red: 245.0 / 255.0, green: 247.0 / 255.0, blue: 247.0 / 255.0)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if let session = model.webSession {
                    WebContainer(session: session)
                        .id(ObjectIdentifier(session))
                        .ignoresSafeArea()
                        .opacity(showsWebPage ? 1 : 0)
                        .allowsHitTesting(showsWebPage)
                        .accessibilityHidden(!showsWebPage)
                }
                if !model.webReady && !model.openingCachedWeb {
                    connectionPage
                        .transition(.opacity)
                }
                if showsNativeMenu { startupMenu }
            }
            .overlay(alignment: .bottom) {
                if showsWebPage && model.showingZoomBar {
                    PageZoomFloatingBar(
                        percent: model.pageZoomPercent,
                        accent: accent,
                        onApply: { value, persist in
                            model.setPageZoomPercent(value, persist: persist)
                        },
                        onDone: {
                            model.showingZoomBar = false
                        }
                    )
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsWebPage)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.showingZoomBar)
            .background(webBackdrop.ignoresSafeArea())
            .toolbar(model.webReady || model.openingCachedWeb ? .hidden : .automatic, for: .navigationBar)
        }
        .tint(accent)
        .onChange(of: model.showingDetails) { _, showing in
            if showing { model.showingZoomBar = false }
        }
        .sheet(isPresented: $model.showingDetails) { detailsSheet }
        .sheet(isPresented: $model.showingRoutes) {
            NavigationStack {
                routesView
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { model.showingRoutes = false } } }
            }
            .tint(accent)
        }
    }

    private var detailsSheet: some View {
        NavigationStack {
            List {
                if let preferred = model.preferredEndpoint,
                   model.health.warning == .connection || model.failure?.kind == .connection || (model.webSession != nil && !model.connected) {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("当前已固定地址（\(preferred.absoluteString)），连不上时不会自动切换或搜索局域网。可切回自动选路或更换地址。")
                                .font(.subheadline)
                                .foregroundStyle(Color(uiColor: .systemRed))
                            Button("切回自动选路") {
                                Task { await model.selectRoutePreference(nil) }
                            }
                            .disabled(model.switchingRoute || model.pairingInProgress)
                        }
                    }
                }
                if showsWebPage || model.openingCachedWeb {
                    Section("电脑") { computerChoices }
                }
                Section("连接详情") {
                    Text(model.connectionDetails).font(.subheadline).textSelection(.enabled)
                    if let loginURL = network.loginURL {
                        Link("打开 Tailscale 登录", destination: loginURL)
                    }
                    if model.selectedComputer != nil && !model.addingComputer {
                        NavigationLink("连接方式与地址") { routesView }
                    }
                    if model.paired && model.failure?.kind.retriesWeb != true {
                        Button("立即检查") {
                            Task { await model.reconnect(manually: true) }
                        }.disabled(model.busy)
                    }
                    if hasWebRecovery {
                        Button("重新连接") {
                            model.showingDetails = false
                            Task { await model.connectFromHome() }
                        }
                        Button("断开连接") {
                            model.showingDetails = false
                            model.disconnect()
                            network.beginStop()
                        }
                    }
                    Toggle("启动 App 时自动连接", isOn: Binding(get: { model.autoConnectOnLaunch }, set: { model.setAutoConnectOnLaunch($0) }))
                }
                if let session = model.webSession, let cache = session.localCache {
                    LocalCacheSection(cache: cache, onChange: session.localCacheChanged)
                        .id(ObjectIdentifier(session))
                }
                themeAccentSection
                pageZoomSection
                Section("软件更新") {
                    Toggle("检查测试版", isOn: Binding(get: { model.includePrerelease }, set: { model.setPrerelease($0) }))
                        .disabled(model.checkingUpdates)
                    Button { Task { await model.checkUpdates() } } label: {
                        Label(model.checkingUpdates ? "正在检查更新…" : "检查更新", systemImage: "arrow.triangle.2.circlepath")
                    }.disabled(model.checkingUpdates)
                    Text(model.updateMessage).font(.subheadline).foregroundStyle(.secondary)
                    ForEach(Array(model.updateDownloads.prefix(3).enumerated()), id: \.offset) { index, mirror in
                        Link(index == 0 ? "下载更新（\(mirror.label)）" : "备用下载（\(mirror.label)）", destination: mirror.downloadURL)
                    }
                    if let url = model.releaseURL { Link("查看发布说明", destination: url) }
                }
            }
            .navigationTitle("更多").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { model.showingDetails = false } } }
        }.tint(accent)
    }

    private var routesView: some View {
        let current = model.selectedComputer
        let reported = current?.reportedEndpoints ?? []
        let manual = Set(model.manualEndpoints)
        let preferred = model.preferredEndpoint
        let active = model.activeEndpoint
        let hasManual = !manual.isEmpty
        return List {
            if model.switchingRoute {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在切换连接…").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            if model.localNetworkPermissionDenied {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("未开启本地网络权限，无法在局域网自动发现或连接电脑。请在系统设置中允许 WeQ Remote 访问本地网络。")
                            .font(.subheadline)
                            .foregroundStyle(Color(uiColor: .systemOrange))
                        Button("打开系统设置") { openAppSettings() }
                    }
                }
            }
            if let switchError = model.routeSwitchError {
                Section {
                    Text(switchError).font(.subheadline).foregroundStyle(Color(uiColor: .systemRed))
                }
            } else if let refreshNotice = model.routeRefreshNotice {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            if refreshNotice.kind == .progress {
                                ProgressView()
                            }
                            Text(refreshNotice.message)
                                .font(.subheadline)
                                .foregroundStyle(
                                    refreshNotice.kind == .success ? Color(uiColor: .systemGreen) :
                                        refreshNotice.kind == .warning ? Color(uiColor: .systemOrange) : .secondary
                                )
                        }
                        if refreshNotice.offersReconnect && preferred == nil {
                            Button("使用自动选路立即重连") {
                                Task { await model.selectRoutePreference(nil) }
                            }
                            .disabled(model.switchingRoute || model.pairingInProgress || model.probingRoutes)
                        }
                    }
                }
            }
            Section {
                Button {
                    Task { await model.selectRoutePreference(nil) }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动（并发探测，推荐）")
                            Text(preferred == nil && !model.connected
                                ? "同时探测局域网与 Tailscale，点击可立即重新选路"
                                : "同时探测局域网与 Tailscale，使用最先响应的地址")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if preferred == nil { Image(systemName: "checkmark").foregroundStyle(accent) }
                    }
                }
                .disabled(model.switchingRoute || model.pairingInProgress)
            } footer: {
                Text("固定单条地址后，连不上时不会自动切换，可随时切回自动。")
            }
            Section {
                ForEach(model.availableEndpoints, id: \.self) { url in
                    let isSelected = url == preferred
                    let isInUse = model.connected && url == active
                    let isManual = manual.contains(url)
                    let isMissing = !isManual && !reported.contains(url)
                    Button {
                        Task { await model.selectRoutePreference(url) }
                    } label: {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(RemoteRouteKind.classify(url).rawValue).font(.subheadline.weight(.medium))
                                    if isInUse {
                                        Text("使用中").font(.caption2.weight(.medium))
                                            .foregroundStyle(accent)
                                            .padding(.horizontal, 6).padding(.vertical, 1)
                                            .background(accent.opacity(0.14), in: Capsule())
                                    }
                                    if isManual {
                                        Text("手动").font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6).padding(.vertical, 1)
                                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                                    }
                                    if isMissing {
                                        Text("电脑当前未上报").font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(url.absoluteString).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if let probe = model.routeProbes[url] {
                                    switch probe {
                                    case .checking:
                                        Text("探测中…").font(.caption2).foregroundStyle(.secondary)
                                    case .reachable(let requestMs, let connectMs):
                                        let label = connectMs.map { "可达，\(requestMs) ms（建连 \($0) ms）" } ?? "可达，\(requestMs) ms（含建连）"
                                        Text(label).font(.caption2).foregroundStyle(Color(uiColor: .systemGreen))
                                    case .inactive(let reason):
                                        Text(reason).font(.caption2).foregroundStyle(.secondary)
                                    case .failed(let reason):
                                        Text(reason).font(.caption2).foregroundStyle(Color(uiColor: .systemRed))
                                    }
                                }
                            }
                            Spacer()
                            if isSelected { Image(systemName: "checkmark").foregroundStyle(accent) }
                        }
                    }
                    .disabled(model.switchingRoute || model.pairingInProgress)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if isManual {
                            Button("移除", role: .destructive) {
                                Task { await model.removeManualEndpoint(url) }
                            }
                            .disabled(model.probingRoutes || model.switchingRoute || model.pairingInProgress)
                        }
                    }
                    .contextMenu {
                        if isManual {
                            Button(role: .destructive) {
                                Task { await model.removeManualEndpoint(url) }
                            } label: {
                                Label("移除手动地址", systemImage: "trash")
                            }
                            .disabled(model.probingRoutes || model.switchingRoute || model.pairingInProgress)
                        }
                    }
                }
            } header: {
                Text("已保存地址")
            } footer: {
                Text(hasManual
                    ? "点击单条地址会固定连接，仅重连请点上方「自动」。左滑或长按手动添加的地址可移除。"
                    : "点击单条地址会固定连接，仅重连请点上方「自动」。")
            }
            Section {
                Button {
                    newRouteText = ""
                    newRouteError = nil
                    showingAddRoute = true
                } label: {
                    Label("手动添加地址", systemImage: "plus.circle")
                }
                .disabled(model.probingRoutes || model.switchingRoute || model.pairingInProgress || model.manualEndpoints.count >= SavedConnection.maxManualEndpoints)
                Button {
                    Task { await model.probeAllRoutes() }
                } label: {
                    HStack {
                        Text(model.probingRoutes ? "正在刷新与探测…" : "刷新并探测")
                        Spacer()
                        if model.probingRoutes { ProgressView() }
                    }
                }
                .disabled(model.probingRoutes || model.switchingRoute || model.pairingInProgress || model.availableEndpoints.isEmpty)
            } footer: {
                Text("「刷新并探测」会并发测速已有地址、同步电脑最新地址列表，并扫描同局域网内的新地址。")
            }
        }
        .navigationTitle("连接方式与地址")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { model.clearRouteRefreshNotice() }
        .sheet(isPresented: $showingAddRoute) { addRouteSheet }
    }

    private var addRouteSheet: some View {
        let hasFingerprint = model.selectedComputer?.hasFingerprint == true
        let canUseEmbedded = model.selectedComputer?.canUseEmbedded == true
        let placeholder = hasFingerprint ? "例如 192.168.1.8:7691" : "例如 http://100.64.0.1:7691"
        let hint: String = {
            if hasFingerprint && canUseEmbedded {
                return "支持局域网私有 IPv4 或 Tailscale 地址，省略协议默认 https://，内嵌 Tailscale 请以 http:// 开头。会复用当前电脑的证书指纹与授权。"
            }
            if hasFingerprint {
                return "支持局域网私有 IPv4 或系统 Tailscale 地址，省略协议默认 https://。会复用当前电脑的证书指纹与授权。"
            }
            return "当前为旧版内嵌配对，仅支持 http://100.64.x.x:端口 地址。"
        }()
        return NavigationStack {
            Form {
                Section {
                    TextField(placeholder, text: $newRouteText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                        .submitLabel(.done)
                        .onSubmit { submitManualRoute() }
                        .onChange(of: newRouteText) { _, _ in
                            if newRouteError != nil { newRouteError = nil }
                        }
                        .accessibilityIdentifier("manualRouteInput")
                    if let newRouteError {
                        Text(newRouteError)
                            .font(.footnote)
                            .foregroundStyle(Color(uiColor: .systemRed))
                    }
                } header: {
                    Text("电脑地址")
                } footer: {
                    Text(hint)
                }
            }
            .navigationTitle("添加电脑地址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showingAddRoute = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") { submitManualRoute() }
                        .disabled(newRouteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .tint(accent)
        .presentationDetents([.medium])
    }

    private func submitManualRoute() {
        if let error = model.addManualEndpoint(newRouteText) {
            newRouteError = error
        } else {
            showingAddRoute = false
        }
    }

    private var themeAccentSection: some View {
        let following = model.syncComputerThemeAccent && model.computerThemeAccent != nil
        let current = model.themeAccent.isEmpty ? RemoteThemeAccent.defaultColor : model.themeAccent
        return Section("主题色") {
            Toggle("同步电脑主题色", isOn: Binding(get: { model.syncComputerThemeAccent }, set: model.setSyncComputerThemeAccent))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 3), spacing: 0) {
                ForEach(RemoteThemeAccent.presets.indices, id: \.self) { index in
                    let (hex, name) = RemoteThemeAccent.presets[index]
                    let rgb = RemoteThemeAccent.RGB(hex: hex)
                    let selected = current == hex
                    Button { model.setLocalThemeAccent(hex) } label: {
                        Circle().fill(color(rgb))
                            .overlay {
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(rgb.usesDarkInk ? .black : .white)
                                }
                            }
                            .frame(width: 28, height: 28)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(following)
                    .opacity(following && !selected ? 0.65 : 1)
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var pageZoomSection: some View {
        Section("界面缩放") {
            if showsWebPage {
                Button {
                    model.showingDetails = false
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    model.showingZoomBar = true
                } label: {
                    HStack {
                        Text("调整缩放比例")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(RemotePageZoom.label(for: model.pageZoomPercent))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .accessibilityIdentifier("pageZoomEntry")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("缩放比例")
                        Spacer()
                        Text(RemotePageZoom.label(for: model.pageZoomPercent))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(model.pageZoomPercent) },
                            set: { model.setPageZoomPercent(Int($0.rounded()), persist: true) }
                        ),
                        in: Double(RemotePageZoom.minPercent)...Double(RemotePageZoom.maxPercent),
                        step: 1
                    )
                    .tint(accent)
                    .accessibilityLabel("界面缩放比例")
                    if model.pageZoomPercent != RemotePageZoom.defaultPercent {
                        Button("还原默认（100%）") {
                            model.setPageZoomPercent(RemotePageZoom.defaultPercent, persist: true)
                        }
                        .font(.subheadline)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var startupMenu: some View {
        GeometryReader { geometry in
            let safe = geometry.safeAreaInsets
            let width = geometry.size.width + safe.leading + safe.trailing
            let height = geometry.size.height + safe.top + safe.bottom
            let layout = menuInsets(geometry, width: width)
            connectionMenu(label: "连接菜单")
                .buttonStyle(.plain)
                .foregroundStyle(Color(uiColor: .label))
                .padding(.top, layout.top + (width <= 760 && width <= height ? 6 : 0))
                .padding(.trailing, layout.trailing)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .ignoresSafeArea(.keyboard)
    }

    private func menuInsets(_ geometry: GeometryProxy, width: CGFloat) -> (top: CGFloat, trailing: CGFloat) {
        if #available(iOS 26.0, *) {
            let safe = geometry.safeAreaInsets
            let left = geometry.containerCornerInsets.topLeading
            let right = geometry.containerCornerInsets.topTrailing
            let leftInset = left.height > safe.top && left.width > safe.leading ? left.width - safe.leading + 8 : 0
            let rightInset = right.height > safe.top && right.width > safe.trailing ? right.width - safe.trailing + 8 : 0
            if leftInset + rightInset > 0, width - safe.leading - safe.trailing - leftInset - rightInset < 240 {
                return (ceil(max(left.height, right.height) - safe.top), 12)
            }
            return (0, max(12, ceil(rightInset)))
        }
        return (0, 12)
    }

    // 首页是三段式：顶部状态条、居中状态区、底部操作坞。内容不再全挤在顶部。
    private var connectionPage: some View {
        GeometryReader { page in
            VStack(spacing: 0) {
                topBar.padding(.top, 8)
                GeometryReader { viewport in
                    ScrollView {
                        HomeStatusLayout(
                            viewportHeight: viewport.size.height,
                            preferredInset: page.size.height * 0.36 - 52 - heroMarkHeight / 2
                        ) {
                            hero
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDismissesKeyboard(.interactively)
                }
                dock.padding(.bottom, 28)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 496)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && !model.pairingInProgress { pairingTask?.cancel() }
        }
        .onDisappear { if !model.pairingInProgress { pairingTask?.cancel() } }
        .task { if EmbeddedNetwork.integrationControl != nil { await network.start() } }
        .sheet(isPresented: $scanning) {
            NavigationStack {
                ScannerView(onScan: { model.invitationText = $0; scanning = false; pair(updating: scannerUpdatesConnection) }, onError: { scanning = false; cameraError = true })
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle("扫描配对码").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("取消") { scanning = false } }
                        ToolbarItem(placement: .topBarTrailing) {
                            PhotosPicker(selection: $scannerPickedPhoto, matching: .images) {
                                Label("相册", systemImage: "photo.on.rectangle")
                            }
                            .disabled(decodingPhotoQR)
                        }
                    }
                    .alert("无法识别配对码", isPresented: Binding(get: { scannerPhotoError != nil }, set: { if !$0 { scannerPhotoError = nil } })) {
                        Button("好", role: .cancel) {}
                    } message: {
                        Text(scannerPhotoError ?? "")
                    }
            }
            .tint(accent)
        }
        .onChange(of: scanning) { _, isPresented in
            if !isPresented {
                photoDecodeTask?.cancel()
                photoDecodeTask = nil
                decodingPhotoQR = false
                scannerPhotoError = nil
            }
        }
        .photosPicker(isPresented: $photoPickerPresented, selection: $pickedPhoto, matching: .images)
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            pickedPhoto = nil
            decodePickedPhoto(item, updating: photoUpdatesConnection, fromScanner: false)
        }
        .onChange(of: scannerPickedPhoto) { _, item in
            guard let item else { return }
            scannerPickedPhoto = nil
            decodePickedPhoto(item, updating: scannerUpdatesConnection, fromScanner: true)
        }
        .alert("相机不可用", isPresented: $cameraError) {
            Button("取消", role: .cancel) {}
            Button("从相册选择") {
                photoUpdatesConnection = scannerUpdatesConnection
                photoPickerPresented = true
            }
        } message: {
            Text("可在系统设置中允许相机访问，或从相册选择二维码图片、粘贴配对链接。")
        }
        .alert("删除电脑？", isPresented: Binding(get: { deletingComputer != nil }, set: { if !$0 { deletingComputer = nil } }), presenting: deletingComputer) { computer in
            Button("取消", role: .cancel) {}
            Button("删除电脑", role: .destructive) { model.forget(id: computer.id) }
        } message: { computer in
            Text("将移除本机的「\(computer.label)」和对应缓存。电脑上的设备授权不会撤销。")
        }
        .alert("重命名电脑", isPresented: Binding(get: { renamingComputer != nil }, set: { if !$0 { renamingComputer = nil } }), presenting: renamingComputer) { computer in
            TextField(computer.address, text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") {
                do { try model.renameComputer(computer.id, to: renameText) }
                catch { renameFailed = true }
            }
        }
        .alert("无法保存电脑名称", isPresented: $renameFailed) { Button("好", role: .cancel) {} }
        .alert("重置本机凭据？", isPresented: $confirmingCredentialReset) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) { model.resetCorruptedCredentials() }
        } message: {
            Text("将清除损坏的本机连接凭据，需要重新扫码配对。")
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            computerMenu
            Text("WeQ Remote")
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 8)
            statusPill
            if showsNativeMenu { Color.clear.frame(width: 44, height: 44) }
            else { connectionMenu(label: "更多") }
        }
    }

    @ViewBuilder private var computerChoices: some View {
        ForEach(model.savedComputers.computers) { computer in
            let current = computer.id == model.savedComputers.selectedID
            Button {
                guard !current else { return }
                model.showingDetails = false
                Task { await model.switchComputer(computer.id) }
            } label: {
                Label(computer.label, systemImage: current ? "checkmark" : "desktopcomputer")
            }
            .accessibilityAddTraits(current ? .isSelected : [])
            .disabled(model.pairingInProgress)
        }
        Button {
            model.showingDetails = false
            model.beginAddingComputer()
        } label: { Label("添加电脑", systemImage: "plus") }
        .disabled(model.pairingInProgress || model.addingComputer)
    }

    private var computerMenu: some View {
        Menu {
            Section { computerChoices }
            if let computer = model.selectedComputer, !model.addingComputer {
                Section {
                    Button { Task { await scan(updating: true) } } label: { Label("更新连接资料", systemImage: "qrcode.viewfinder") }
                    Button {
                        renameText = computer.name ?? ""
                        renamingComputer = computer
                    } label: { Label("重命名当前电脑", systemImage: "pencil") }
                    Button(role: .destructive) { deletingComputer = computer } label: { Label("删除当前电脑", systemImage: "trash") }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "desktopcomputer").font(.system(size: 15, weight: .semibold))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(accent)
            .frame(width: 44, height: 30)
            .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("切换电脑")
        .accessibilityIdentifier("computerMenu")
    }

    private func connectionMenu(label: String) -> some View {
        Button { model.showingDetails = true } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier("connectionMenu")
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle().fill(statusTint).frame(width: 6, height: 6)
            Text(statusText).font(.caption.weight(.medium))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        .overlay(Capsule().strokeBorder(Color(uiColor: .separator).opacity(0.5), lineWidth: 0.5))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("connectionStatus")
    }

    private var statusText: String {
        if model.code != nil { return "等待批准" }
        if !model.addingComputer && (model.rememberedComputer || model.paired) { return "已配对" }
        if loadingStage != nil { return "连接中" }
        return "未配对"
    }

    private var statusTint: Color {
        (statusText == "连接中" || model.code != nil) ? accent : Color(uiColor: .tertiaryLabel)
    }

    private var heroTitle: String {
        if let stage = loadingStage { return stage }
        if let failure = model.failure { return failure.kind.title }
        if model.addingComputer { return "添加电脑" }
        if let computer = model.selectedComputer { return computer.label }
        return "连接电脑"
    }

    private var heroDetail: String {
        if model.code != nil { return "在电脑上核对校验码，并允许这台手机访问" }
        if model.webSession != nil, !model.webReady {
            let note = model.unversionedComputerWeb && !model.hasCachedWeb ? "\n电脑未提供离线包（开发版或旧版），首次资源较多" : ""
            if let progress = model.webDownload { return progress.detail + note }
            if let progress = model.webDevelopmentProgress { return progress.detail + note }
            return (model.computerAddress ?? "页面准备好后自动进入") + note
        }
        if model.busy {
            if model.discoveringLan { return "旧地址暂不可达，正在搜索同局域网的电脑" }
            return model.computerAddress ?? "正在准备与电脑的连接"
        }
        if model.error != nil { return model.computerAddress ?? "" }
        if !model.addingComputer, let computer = model.selectedComputer {
            return computer.name == nil ? "已保存的电脑" : computer.address
        }
        return "在电脑上的 WeQ 生成配对码，扫码、选图或粘贴链接即可连接"
    }

    private var hero: some View {
        VStack(spacing: 20) {
            heroMark
            VStack(spacing: 10) {
                Text(heroTitle)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("computerState")
                let detail = heroDetail
                if !detail.isEmpty {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let code = model.code {
                Text(code)
                    .font(.largeTitle.monospaced().weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .textSelection(.enabled)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 14)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(uiColor: .separator).opacity(0.4), lineWidth: 0.5))
                    .accessibilityLabel("校验码 \(code)")
            }
            if let error = model.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Color(uiColor: .systemRed))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("connectionError")
            }
            if let loginURL = network.loginURL, !model.webReady {
                Link("打开 Tailscale 登录", destination: loginURL)
                    .buttonStyle(.bordered)
            }
            if model.failure != nil, !model.addingComputer, model.preferredEndpoint != nil, !model.webReady {
                Button("切回自动选路") {
                    Task { await model.selectRoutePreference(nil) }
                }
                .buttonStyle(.bordered)
            } else if model.failure?.kind == .connection, !model.addingComputer, model.selectedComputer != nil, model.preferredEndpoint == nil, !model.webReady {
                HStack(spacing: 10) {
                    if model.localNetworkPermissionDenied {
                        Button("打开系统设置") { openAppSettings() }
                            .buttonStyle(.bordered)
                    }
                    Button("连接方式与地址") { model.showingRoutes = true }
                        .buttonStyle(.bordered)
                }
            }
            if let credentialError = model.credentialsError, !model.webReady {
                VStack(spacing: 8) {
                    Text(credentialError == .temporaryLock ? "本机凭据暂时锁定，请解锁设备后重试。" : "本机保存的电脑凭据已损坏，可重置后重新配对。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if credentialError == .temporaryLock {
                        Button("重试读取凭据") { model.retryLoadCredentials() }
                            .buttonStyle(.bordered)
                    } else {
                        Button("重置本机凭据", role: .destructive) { confirmingCredentialReset = true }
                            .buttonStyle(.bordered)
                    }
                }
            }
            if model.paired && model.testMode {
                Button { Task { await model.refresh() } } label: { Label("验证连通", systemImage: "arrow.clockwise") }
                    .buttonStyle(.bordered)
                    .disabled(model.busy)
                    .accessibilityIdentifier("verifyConnection")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("connectionProgress")
    }

    private var heroMark: some View {
        ZStack {
            Circle()
                .fill(accent.opacity(0.10))
                .frame(width: 108, height: 108)
            Circle()
                .strokeBorder(accent.opacity(0.16), lineWidth: 1)
                .frame(width: 142, height: 142)
            if loadingStage != nil, let progress = model.webDownload, progress.showsRing {
                Circle()
                    .trim(from: 0, to: progress.fraction)
                    .stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 138, height: 138)
                    .accessibilityHidden(true)
                VStack(spacing: 4) {
                    Text("资源加载").font(.caption)
                    Text("\(progress.percentage)%")
                        .font(.title2.monospacedDigit().weight(.medium))
                }
                    .foregroundStyle(accent)
                    .frame(width: 104, height: 60)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("资源加载 \(progress.percentage)%")
            } else if loadingStage != nil, model.webDownload == nil, let resources = model.webDevelopmentProgress {
                TimelineView(.animation(paused: reduceMotion)) { context in
                    let angle = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4 * 360
                    Circle()
                        .trim(from: 0, to: 0.22)
                        .stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(angle - 90))
                        .frame(width: 138, height: 138)
                }
                .accessibilityHidden(true)
                VStack(spacing: 4) {
                    Text("资源加载").font(.caption)
                    Text("\(resources.completed) 项").font(.title2.monospacedDigit().weight(.medium))
                }
                .foregroundStyle(accent)
                .frame(width: 104, height: 60)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("已完成 \(resources.completed) 项资源")
            } else if loadingStage != nil {
                ProgressView().controlSize(.large).tint(accent)
            } else {
                Image(systemName: model.error != nil ? "exclamationmark.triangle" : "desktopcomputer")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(accent)
            }
        }
        .frame(height: heroMarkHeight)
        .accessibilityHidden(loadingStage == nil || !(model.webDownload?.showsRing ?? (model.webDevelopmentProgress != nil)))
    }

    // 主操作贴近拇指：底部操作坞随状态切换扫码、链接或已保存电脑的入口。
    @ViewBuilder private var dock: some View {
        let showsCachedWeb = model.hasCachedWeb && !model.isConnecting
        VStack(spacing: 12) {
            if model.addingComputer {
                if canPair { scanActionRow; linkField }
                Button("取消添加电脑") {
                    photoDecodeTask?.cancel()
                    photoDecodeTask = nil
                    decodingPhotoQR = false
                    pairingTask?.cancel()
                    model.cancelAddingComputer()
                }.frame(minHeight: 44)
            } else if model.rememberedComputer || model.isConnecting {
                reconnectRow
                if model.rememberedComputer {
                    // 为缓存入口保留位置，连接与停止使用同一行。
                    Button { Task { await model.openCachedWeb() } } label: {
                        Text("直接进入本地缓存界面")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .frame(minHeight: 44)
                    }
                    .opacity(showsCachedWeb ? 1 : 0)
                    .allowsHitTesting(showsCachedWeb)
                    .accessibilityHidden(!showsCachedWeb)
                }
            } else if canPair {
                scanActionRow
                linkField
            }
        }
    }

    private var canPair: Bool {
        model.code == nil && (model.addingComputer || !model.rememberedComputer) && !model.paired
    }

    private var scanActionRow: some View {
        HStack(spacing: 10) {
            scanButton
            albumButton
        }
    }

    private var albumButton: some View {
        Button {
            pairingTask?.cancel()
            model.preparePairing()
            photoUpdatesConnection = false
            photoPickerPresented = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "photo.on.rectangle").font(.system(size: 18, weight: .medium))
                Text("相册").font(.headline)
            }
            .foregroundStyle(accent)
            .padding(.horizontal, 16)
            .padding(.vertical, 18)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(PressableButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel("从相册选择二维码")
        .accessibilityIdentifier("pickPairingPhoto")
        .disabled(model.busy || decodingPhotoQR)
        .opacity(model.busy || decodingPhotoQR ? 0.55 : 1)
    }

    private var scanButton: some View {
        let needsAuthorization = model.failure?.kind == .authorization
        return Button { Task { await scan() } } label: {
            HStack(spacing: 12) {
                Image(systemName: "qrcode.viewfinder").font(.system(size: 21, weight: .medium))
                Text(needsAuthorization ? "重新配对" : "扫码连接").font(.headline)
            }
            .foregroundStyle(actionInk)
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
            .background(actionFill, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(PressableButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(needsAuthorization ? "重新配对" : "扫码")
        .disabled(model.busy || decodingPhotoQR)
        .opacity(model.busy || decodingPhotoQR ? 0.55 : 1)
    }

    private var linkField: some View {
        HStack(spacing: 10) {
            Image(systemName: "link").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
            TextField("粘贴配对链接", text: $model.invitationText, axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .lineLimit(1...3).privacySensitive().accessibilityIdentifier("pairingLink")
                .font(.body)
                .submitLabel(.go).onSubmit { pair() }
                .onChange(of: model.invitationText) { _, value in if !value.isEmpty { model.preparePairing() } }
            if !model.invitationText.isEmpty {
                Button { pair() } label: {
                    Image(systemName: "arrow.right").font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(actionInk)
                        .frame(width: 34, height: 34)
                        .background(actionFill, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("连接电脑").accessibilityIdentifier("pairComputer").disabled(model.busy)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 9)
        .frame(minHeight: 54)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5))
    }

    private var reconnectRow: some View {
        Button {
            if model.isConnecting { stopConnection() }
            else if model.canReloadFailedWeb { model.reloadFailedWeb() }
            else { pairingTask = Task { await model.connectFromHome() } }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: reconnectIcon).font(.system(size: 15, weight: .semibold))
                Text(reconnectTitle).font(.headline)
            }
            .foregroundStyle(accent)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(PressableButtonStyle(reduceMotion: reduceMotion))
        .accessibilityIdentifier("connectComputer")
    }

    private var reconnectTitle: String {
        if model.canReloadFailedWeb { return "重新加载" }
        if model.isConnecting { return "停止" }
        return model.failure == nil ? "连接" : "重新连接"
    }

    private var reconnectIcon: String {
        if model.canReloadFailedWeb { return "arrow.clockwise" }
        return model.isConnecting ? "stop.fill" : "arrow.right"
    }

    private func pair(updating: Bool = false) { pairingTask = Task { await model.pair(updating: updating) } }

    private func stopConnection() {
        pairingTask?.cancel()
        model.disconnect()
        network.beginStop()
    }

    private func decodePickedPhoto(_ item: PhotosPickerItem, updating: Bool, fromScanner: Bool) {
        guard !decodingPhotoQR else { return }
        photoDecodeTask?.cancel()
        decodingPhotoQR = true
        photoDecodeTask = Task {
            defer {
                decodingPhotoQR = false
                photoDecodeTask = nil
            }
            let data = try? await item.loadTransferable(type: Data.self)
            guard !Task.isCancelled, !fromScanner || scanning else { return }
            guard let data else {
                let message = QRCodeImageError.unreadableImage.localizedDescription
                if fromScanner { scannerPhotoError = message }
                else if updating { model.showVerificationError(message) }
                else { model.showPairingError(message) }
                return
            }
            let result = await Task.detached(priority: .userInitiated) {
                QRCodeImageDecoder.decodePairingInvitation(from: data)
            }.value
            guard !Task.isCancelled, !fromScanner || scanning else { return }
            switch result {
            case .success(let invitation):
                if fromScanner { scanning = false }
                if !updating { model.preparePairing() }
                model.invitationText = invitation
                pair(updating: updating)
            case .failure(let error):
                let message = error.localizedDescription
                if fromScanner { scannerPhotoError = message }
                else if updating { model.showVerificationError(message) }
                else { model.showPairingError(message) }
            }
        }
    }

    private func scan(updating: Bool = false) async {
        photoDecodeTask?.cancel()
        photoDecodeTask = nil
        decodingPhotoQR = false
        scannerPhotoError = nil
        pairingTask?.cancel()
        scannerUpdatesConnection = updating
        if !updating { model.preparePairing() }
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        if allowed && DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            scanning = true
        } else {
            cameraError = true
        }
    }
}

private struct HomeStatusLayout: Layout {
    let viewportHeight: CGFloat
    let preferredInset: CGFloat

    private func topInset(for contentHeight: CGFloat) -> CGFloat {
        max(0, min(preferredInset, viewportHeight - contentHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: size.height + topInset(for: size.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let contentProposal = ProposedViewSize(width: bounds.width, height: nil)
        let size = content.sizeThatFits(contentProposal)
        content.place(at: CGPoint(x: bounds.minX, y: bounds.minY + topInset(for: size.height)), anchor: .topLeading, proposal: contentProposal)
    }
}

private struct PressableButtonStyle: ButtonStyle {
    var reduceMotion: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.975 : 1))
            .opacity(configuration.isPressed ? 0.9 : 1)
    }
}

private struct PageZoomFloatingBar: View {
    let percent: Int
    let accent: Color
    let onApply: (Int, Bool) -> Void
    let onDone: () -> Void

    @State private var draftPercent: Int
    @State private var hasUncommittedDraft = false
    @State private var pendingApply: Task<Void, Never>?
    @State private var lastAppliedAt: Date = .distantPast

    init(percent: Int, accent: Color, onApply: @escaping (Int, Bool) -> Void, onDone: @escaping () -> Void) {
        self.percent = percent
        self.accent = accent
        self.onApply = onApply
        self.onDone = onDone
        _draftPercent = State(initialValue: RemotePageZoom.clamped(percent))
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("界面缩放")
                        .font(.subheadline.weight(.semibold))
                    Text(RemotePageZoom.label(for: draftPercent))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(accent)
                        .accessibilityIdentifier("pageZoomValue")
                }
                Spacer(minLength: 8)
                Button("还原") {
                    commit(RemotePageZoom.defaultPercent)
                }
                .font(.subheadline)
                .disabled(draftPercent == RemotePageZoom.defaultPercent)
                .accessibilityIdentifier("pageZoomReset")
                Button("完成") {
                    commit(draftPercent)
                    onDone()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent)
                .accessibilityIdentifier("pageZoomDone")
            }
            HStack(spacing: 10) {
                Text("\(RemotePageZoom.minPercent)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { Double(draftPercent) },
                        set: { value in
                            let next = RemotePageZoom.clamped(Int(value.rounded()))
                            guard next != draftPercent else { return }
                            draftPercent = next
                            hasUncommittedDraft = true
                            scheduleThrottledApply(next)
                        }
                    ),
                    in: Double(RemotePageZoom.minPercent)...Double(RemotePageZoom.maxPercent),
                    step: 1,
                    onEditingChanged: { editing in
                        if !editing { commit(draftPercent) }
                    }
                )
                .tint(accent)
                .accessibilityLabel("界面缩放比例")
                .accessibilityIdentifier("pageZoomSlider")
                Text("\(RemotePageZoom.maxPercent)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .onChange(of: percent) { _, updated in
            if pendingApply == nil && !hasUncommittedDraft && updated != draftPercent {
                draftPercent = RemotePageZoom.clamped(updated)
            }
        }
        .onDisappear {
            if pendingApply != nil || hasUncommittedDraft {
                pendingApply?.cancel()
                pendingApply = nil
                hasUncommittedDraft = false
                onApply(draftPercent, true)
            }
        }
    }

    private func scheduleThrottledApply(_ next: Int) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastAppliedAt)
        if elapsed >= 0.09 {
            pendingApply?.cancel()
            pendingApply = nil
            lastAppliedAt = now
            onApply(next, false)
            return
        }
        let delayMs = max(16, Int(((0.09 - elapsed) * 1000).rounded()))
        pendingApply?.cancel()
        pendingApply = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(delayMs)) } catch { return }
            guard !Task.isCancelled else { return }
            pendingApply = nil
            lastAppliedAt = Date()
            onApply(draftPercent, false)
        }
    }

    private func commit(_ value: Int) {
        let clamped = RemotePageZoom.clamped(value)
        pendingApply?.cancel()
        pendingApply = nil
        draftPercent = clamped
        hasUncommittedDraft = false
        lastAppliedAt = Date()
        onApply(clamped, true)
    }
}
