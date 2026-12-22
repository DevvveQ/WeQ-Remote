# WeQ Remote 开发约定

- 本仓库维护 iOS／Android 客户端、协议、网络与原生 WebView。聊天页面、业务 API、数据库、电脑授权与网络入口由 WeQ 维护。
- 修改前读[根 README](README.md)、[协议](docs/protocol.md)和对应平台说明（[iOS](apps/ios/README.md)／[Android](apps/android/README.md)）。优先复用现有实现。使用中文文档和 Conventional Commits 中文提交。
- `dev` 是开发基线，`main` 用于发布。完成适用验证后，只提交本任务改动并推送至当前跟踪分支（开发基线为 `origin/dev`）；共享分支禁止强制推送。创建远端、发版、打标签、开 PR、委派或联系其他 Agent 需要用户授权。
- 每次生成新安装包前递增对应平台构建号。iOS 改 [project.yml](apps/ios/project.yml) 的 `CURRENT_PROJECT_VERSION`，Android 改 [AndroidManifest.xml](apps/android/AndroidManifest.xml) 的 `versionCode`。构建后核对产物。仅编译检查、复用或重传已有产物不递增。版本号可按语义化版本自行演进。
- 按改动范围选最小充分验证。优先受影响模块的已有用例，Go 并发改动查竞态，平台集成改动做对应构建，涉及协议、并发、持久化状态、迁移或失败恢复时补回归。文案、图标、局部样式与入口增删通常检查差异即可。区分编译、安装、合成测试、真实网络及性能验收。
- 应用命名空间统一使用 `io.github.weqdevs.remote`。其他身份标识采用项目公开域名，个人域名留在本地配置；仓内引用写成相对路径，仓外位置通过显式参数传入。旧身份安装留在原身份下继续运行，迁移由用户显式发起。测试只清理自己创建的数据，用户凭据和已有应用状态保持原样。
- 签名证书、描述文件、私有配置、运行身份、设备数据与构建目录保存在 Git 之外。原生依赖复用已有环境，避免复制整套依赖工程。
- 沿用外盘 SDK／模拟器及 `external_disk_guard`，通过 `android-sdk-run`、`ios-simulator-run` 或 `ios-simctl` 使用。使用外盘专用设备，结束后只关闭本轮设备。
- 联调用 `WEQ_DESKTOP_REPO` 指定 WeQ，通过明确的夹具入口调用。产品构建独立于桌面仓库，手机源码不导入桌面私有模块。
