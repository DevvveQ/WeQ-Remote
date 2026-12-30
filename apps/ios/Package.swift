// swift-tools-version: 5.9
import PackageDescription

// 协议单测在宿主机运行，不创建模拟器；App 仍由 XcodeGen 构建。
let package = Package(
    name: "WeQRemoteProtocol",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "WeQRemote", path: "Sources",
                exclude: ["EmbeddedNetwork.swift", "LanDiscoveryBrowser.swift", "RemoteModel.swift", "ScannerView.swift", "WeQRemoteApp.swift", "WebContainer.swift", "RemoteNativeMedia.swift"],
                sources: ["RemoteProtocol.swift", "LanDiscovery.swift", "QRCodeImageDecoder.swift", "RemoteThemeAccent.swift", "RemotePageZoom.swift", "WebDataStore.swift", "BusinessCacheRecords.swift", "WebDownloadProgress.swift", "ConnectionHealth.swift", "ReleaseVersion.swift", "UpdateMirrors.swift", "WebMedia.swift", "RemoteWindowLayout.swift", "RemoteNetworkCost.swift", "RemoteQqImageDownload.swift"]),
        .testTarget(name: "WeQRemoteProtocolTests", dependencies: ["WeQRemote"], path: "Tests",
                    exclude: ["EmbeddedConnectionTests.swift", "WebContainerTests.swift"], sources: ["RemoteProtocolTests.swift", "LanDiscoveryTests.swift", "RemotePageZoomTests.swift", "WebDataStoreTests.swift", "WebDownloadProgressTests.swift", "ConnectionHealthTests.swift", "ReleaseVersionTests.swift", "WebMediaTests.swift", "RemoteWindowLayoutTests.swift", "RemoteNetworkCostTests.swift", "RemoteQqImageDownloadTests.swift"]),
    ]
)
