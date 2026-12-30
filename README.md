<p align="center">
  <img src="./.github/readme-assets/banner.png" alt="WeQ Remote" width="860">
</p>

<p align="center">
  <a href="https://github.com/DevvveQ/WeQ-Remote/releases/latest"><img src="https://img.shields.io/github/v/release/DevvveQ/WeQ-Remote?style=flat-square&label=%E6%9C%80%E6%96%B0%E7%89%88%E6%9C%AC&color=2563eb&labelColor=1e293b" alt="最新版本"></a>
  <a href="https://github.com/DevvveQ/WeQ-Remote"><img src="https://img.shields.io/github/stars/DevvveQ/WeQ-Remote?style=flat-square&label=Stars&color=2563eb&labelColor=1e293b" alt="GitHub Stars"></a>
  <a href="#下载与安装"><img src="https://img.shields.io/badge/%E5%B9%B3%E5%8F%B0-iOS%2017%2B%20%C2%B7%20Android%208.0%2B-0284c7?style=flat-square&labelColor=1e293b" alt="支持平台"></a>
  <a href="https://devvveq.github.io/WeqDocs/guide/remote-web"><img src="https://img.shields.io/badge/%E6%96%87%E6%A1%A3-WeqDocs-0f766e?style=flat-square&labelColor=1e293b" alt="文档站"></a>
  <a href="./LICENSE"><img src="https://img.shields.io/badge/%E8%AE%B8%E5%8F%AF-CC%20BY--NC--SA%204.0-475569?style=flat-square&labelColor=1e293b" alt="许可协议"></a>
</p>

<h2 align="center">在手机上随时查阅电脑里的 QQ 聊天记录</h2>

<p align="center">
  WeQ 的 iOS／Android 客户端。手机负责扫码配对、网络连接与原生 WebView，<br>
  聊天界面、业务功能与设备授权由电脑端的 WeQ 提供。
</p>

<p align="center">
  <a href="https://github.com/DevvveQ/WeQ-Remote/releases/latest"><b>下载最新正式版</b></a> ·
  <a href="https://devvveq.github.io/WeqDocs/guide/remote-web">配对与使用指南</a> ·
  <a href="https://github.com/DevvveQ/WeQ">WeQ 桌面端主仓库</a> ·
  <a href="./CHANGELOG.md">更新日志</a> ·
  <a href="https://qm.qq.com/q/ysMZoAcC1a">QQ 交流群</a>
</p>

<br>

<p align="center">
  <img src="./.github/readme-assets/preview.png" alt="WeQ Remote 移动端界面预览" width="920">
  <br>
  <sub>移动端界面：多电脑连接与离线缓存入口（左）、竖屏会话列表（中）、群聊消息与输入区（右），平板与横屏自动切换多栏布局</sub>
</p>

<br>

## 为什么用 WeQ Remote

<table>
  <tr>
    <td width="50%" valign="top">
      <b>局域网与跨网直连</b><br><br>
      同一局域网通过 HTTPS 直连电脑。出门在外时可配合内嵌或系统 Tailscale 跨网连接，并发探测多条线路，也支持手动添加、测速和固定地址。
    </td>
    <td width="50%" valign="top">
      <b>离线缓存与低流量浏览</b><br><br>
      已查看的会话、聊天正文、图片与头像会保存在手机本机缓存（上限可调），电脑关机或断网时也能离线回看。配合新版电脑端还可直连 QQ 服务器加载媒体。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <b>界面随电脑端同步更新</b><br><br>
      页面与业务能力来自电脑端 WeQ。更新电脑端后，手机原地刷新即可获得新版聊天界面、空间、邮箱与分析功能，日常迭代无需重新安装手机 App。
    </td>
    <td width="50%" valign="top">
      <b>多电脑管理与原生体验</b><br><br>
      一台手机可保存多台电脑并分别隔离凭据与缓存（iOS Keychain／Android Keystore 加密存储）。同时支持深浅模式与 9 款主题色同步，适配软键盘过渡、边缘侧滑与系统分享。
    </td>
  </tr>
</table>

<a id="安装与连接"></a>

## 下载与安装

前往 **[GitHub 最新正式版](https://github.com/DevvveQ/WeQ-Remote/releases/latest)** 下载安装包（每次发布均附 `SHA256SUMS` 校验文件，当前变更见 [更新日志](./CHANGELOG.md)）：

| 平台 | 系统要求 | 安装包 | 说明 |
| --- | --- | --- | --- |
| **Android** | Android 8.0（API 26）及以上 | `arm64` APK | 直接安装即可。发布包使用 CI 调试签名，覆盖安装须与旧包签名一致 |
| **iOS / iPadOS** | iOS 17 及以上 | 真机 `arm64` 未签名 IPA | 需使用自签工具签名后安装，见下方说明 |

> [!NOTE]
> - WeQ Remote 未上架 App Store 或 Google Play，仅通过 GitHub Releases 分发。
> - **iOS 自签说明**：发布的 IPA 为未签名包，可使用 **AltStore**、**SideStore**、**Sideloadly** 或 Xcode 等工具自行签名安装。签名时**须同时对 App 主体与内嵌 Framework 签名**。若希望续签后保留已保存的 Keychain 凭据，请使用原签名账号并保持应用标识（`io.github.weqdevs.remote`）不追加 Team ID。详见 [iOS 构建与 SideStore 说明](apps/ios/README.md)。

## 快速配对

使用前请先在电脑上安装并运行 [WeQ 桌面版](https://github.com/DevvveQ/WeQ/releases)。

1. **开启电脑端服务**：在电脑端 WeQ 打开「设置 → 服务 → 手机连接」，开启「允许 WeQ Remote 连接」并点击「配对设备」生成配对码。同一局域网默认直连，跨网连接可在同一弹窗启用并登录内嵌 Tailscale。
2. **手机扫码并确认**：在 WeQ Remote 扫码、从相册选择二维码图片或粘贴配对链接，在电脑端核对校验码、勾选允许访问的 QQ 账号并批准。
3. **后续自动直连**：批准后凭据会加密保存在本机，下次打开直接连接即可，无需重新扫码或重复审批。

电脑端入网、账号授权管理与撤销设备的完整说明见 [Web 服务与手机连接](https://devvveq.github.io/WeqDocs/guide/remote-web)。

## 连接与本机缓存

- **多电脑切换**：点连接首页左上角的电脑图标，可在已配对电脑之间切换，或选「添加电脑」继续配对。一次连接一台电脑，启动时默认连接上次选中的电脑。菜单里的「重命名当前电脑」可设本机备注名，「删除当前电脑」只移除本机连接与缓存，不撤销电脑端授权。
- **多线路选路与地址管理**：配置系统 Tailscale 时会同时尝试局域网与系统 Tailscale，配置内嵌 Tailscale 时还会并发尝试内嵌线路。任一线路连通后自动同步电脑可用地址，也可在「更多 → 连接方式与地址」手动添加、测速或固定单条地址。已保存地址都连不上或入网 Key 需更新时，可在左上角菜单选择「更新连接资料」，继续沿用原有配对。
- **在线界面与离线缓存**：「连接」会打开电脑当前版本的网页。如果选中的电脑已有缓存，点首页的「直接进入本地缓存界面」就能先查看已保存的内容，需要同步时再连回电脑。网页中的「⋯」支持切换电脑、重新连接与断开，也可调整本机缓存上限（默认 256 MiB，范围 16–4096 MiB）、管理启动时自动连接或使用底部实时浮条无级调节界面缩放比例（70%–150%，仅保存于当前手机）。错误页的「重新加载」只重载当前页面。

## 开发

原生构建只需本仓库和对应平台工具链，电脑端 WeQ 仅用于联调。

| 文档 | 内容 |
| --- | --- |
| [iOS](apps/ios/README.md) | Xcode 构建、签名、SideStore 与测试 |
| [Android](apps/android/README.md) | APK 构建、专用模拟器与测试 |
| [协议](docs/protocol.md) | 配对、选路、网页桥与缓存 |
| [自动化](docs/automation.md) | CI、安装包构建与 GitHub Release |
| [应用图标](resources/brand/README.md) | 源图和生成命令 |
| [迁移记录](MIGRATION.md) | 拆仓历史与旧应用身份 |

## 社区与许可

- **相关链接**：[问题反馈](https://github.com/DevvveQ/WeQ-Remote/issues)、[WeQ 桌面端主仓库](https://github.com/DevvveQ/WeQ)、[WeqDocs 文档站](https://devvveq.github.io/WeqDocs/guide/remote-web)、[更新日志](./CHANGELOG.md)、[QQ 交流群](https://qm.qq.com/q/ysMZoAcC1a)
- **许可协议**：源码沿用 WeQ 的 [CC BY-NC-SA 4.0 许可协议](./LICENSE)。第三方依赖使用各自的许可证，包括 [Tailscale](apps/ios/Support/Tailscale-LICENSE.txt) 和 [Lucide](apps/android/Support/Lucide-LICENSE.txt)。

---

<p align="center">
  <sub>WeQ Remote 为非腾讯官方项目，遵循 <a href="./LICENSE">CC BY-NC-SA 4.0</a> 许可协议发布。</sub>
</p>
