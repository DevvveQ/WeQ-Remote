# WeQ Remote

WeQ Remote 是 WeQ 的 iOS／Android 客户端。手机负责扫码、连接和原生 WebView，聊天页面、业务功能和设备授权由电脑上的 WeQ 提供。

## 安装与连接

- **Android 8.0 及以上**使用 arm64 APK。覆盖安装要求新旧 APK 的签名一致。
- **iOS 17 及以上**使用真机 arm64 IPA。发布的 IPA 为未签名包，安装前须正确签名 App 与内嵌 Framework。

下载 [GitHub 最新正式版](https://github.com/DevvveQ/WeQ-Remote/releases/latest)。当前开发内容见 [更新记录](CHANGELOG.md)。

1. 在电脑的「设置 → 服务 → 手机连接」开启「允许 WeQ Remote 连接」，生成配对码。
2. 手机扫码、从相册选择二维码图片或粘贴配对链接，在电脑核对校验码并批准。后续可用已保存的授权连接。
3. 跨网络连接可使用 WeQ 内嵌的 Tailscale。电脑侧的入网、配对与撤销步骤见 [Web 服务与手机连接](https://devvveq.github.io/WeqDocs/guide/remote-web)。

### 连接与本机缓存

点连接首页左上角的电脑图标，可在已配对的电脑之间切换，或选择「添加电脑」扫码、选图或粘贴链接。一次连接一台电脑，启动时默认连接上次选中的电脑。菜单里的「重命名当前电脑」可设本机备注名；「删除当前电脑」只移除本机的对应连接和缓存，不撤销电脑上的授权。

配置了系统 Tailscale 时，连接会同时尝试局域网和系统 Tailscale。配置了内嵌 Tailscale 时，还会同时尝试内嵌线路。任一线路连接成功后，手机会同步电脑的可用地址；也可在「更多 → 连接方式与地址」中手动添加、测速或固定地址。保存的地址都连不上或入网 Key 需要更新时，可在左上角菜单选择「更新连接资料」，继续使用原有配对。

「连接」会打开电脑当前版本的网页。选中的电脑已有网页缓存时，首页的「直接进入本地缓存界面」可查看这台电脑已保存的内容，等需要同步时再连接。网页中的「⋯」也可切换电脑，并可重新连接、断开和管理启动时自动连接。错误页的「重新加载」只重载当前页面。

## 开发

原生构建只需本仓库和对应平台工具链。电脑端 WeQ checkout 仅用于联调。

| 文档 | 内容 |
| --- | --- |
| [iOS](apps/ios/README.md) | Xcode 构建、签名、SideStore 与测试 |
| [Android](apps/android/README.md) | APK 构建、专用模拟器与测试 |
| [协议](docs/protocol.md) | 配对、选路、网页桥与缓存 |
| [自动化](docs/automation.md) | CI、安装包构建与 GitHub Release |
| [应用图标](resources/brand/README.md) | 源图和生成命令 |
| [迁移记录](MIGRATION.md) | 拆仓历史与旧应用身份 |

源码沿用 WeQ 的 [许可证](LICENSE)。第三方依赖使用各自的许可证，包括 [Tailscale](apps/ios/Support/Tailscale-LICENSE.txt) 和 [Lucide](apps/android/Support/Lucide-LICENSE.txt)。
