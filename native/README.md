# Mail Lite「Aurora」— 原生实现说明

Swift + SwiftUI + AppKit + 系统 WebKit；macOS 14+、Apple Silicon；不含 Electron / Node / Chromium。

## 版本演进摘要（至 0.4.74）

- **0.4.64 – 0.4.74**：优化已发送状态展示与退信解析（`MailSentStatus.swift`、`MailDeliveryStatus.swift`）、转发标记持久化（`RepliedMessageStore.swift`）、阅读排版与多视图同步回归修复；将全部测试文件与夹具代码从 `native/Sources/` 迁移至 `native/Tests/`，确保正式安装包不包含测试或演示夹具逻辑。
- **0.4.61 列表来源国家**：在发件人与时间之间显示来源 IP 对应的国家；主列表及会话子邮件均支持。本机缓存优先，未缓存的可见行仅后台读取邮件头（两个并发），不读取正文或附件，不改变已读状态。该标签表示传输网络的 IP 归属地，不是客户实际位置。
- **0.4.60 会话附件预览**：主邮件和历史邮件共用可操作的附件卡片，点击后在当前邮件内预览 PDF / 光栅图片，显示加载和失败重试状态；其他格式提供系统预览，保留单个保存、全部保存、默认应用打开及共享。
- **0.4.59 邮件来源 IP**：邮件详情和展开的会话卡片显示邮件头中的公网 IP，点击可查看候选地址、来源字段与摘录。经典 QQWry.Dat 的 IPv4 归属地查询完全离线，数据保存在本机 `Application Support/Mail Lite/Native/ip-location`，不随安装包分发第三方数据库。
- **0.4.38 发件通道**：主发送链路采用对照 IPA 实现的 `MailSendAPI`（先获取账号上传域名，普通附件与正文图片分别上传，发送 multipart 参数并核对完整邮件 ID 回执）。缺少 RFC `Message-ID` 的旧邮件/旧任务保留公开 REST 回复通道；选择发生在上传前，发送失败不会自动换通道或重发。**真实 Zoho 上传和投递验收状态需在对外发布前逐项确认。**

## 目录与模块结构

| 文件 / 目录 | 职责 |
|---|---|
| `Sources/main.swift` | 生产应用入口、`NSApplicationDelegate`、主菜单与快捷键（不含测试/夹具分支） |
| `Sources/AppState.swift` | 单一状态源：范围、分页、筛选、搜索、动作、发件箱、账号、标签、角标 |
| `Sources/AccountSession.swift` | 每账号独立 `WKWebsiteDataStore`；登录窗、就绪检测、会话清理 |
| `Sources/MailAPI.swift` / `MailboxAPI.swift` | 受信 origin、CSRF、列表/正文/附件/发送/上传/搜索/会话/动作 |
| `Sources/MailOfficialProtocol.swift` / `MailOfficialAPI.swift` | 私有发送/上传格式、账号上传域名、multipart、回执与诊断 |
| `Sources/ZohoAPI.swift` | 标签、文件夹 CRUD、清空、阻止、假期回复、联系人（部分未实测接口集中隔离） |
| `Sources/ZohoOAuthManager.swift` | OAuth REST API 令牌管理与原生 HTTP 请求 |
| `Sources/MailCache.swift` | SQLite：列表、正文（最近 200 封及固定的离线正文）、账号目录、来源 IP 缓存 |
| `Sources/MailDetail.swift` | HTML 白名单 + CSP；暗色下按亮度重映射邮件自带颜色（保留图片） |
| `Sources/Outbox.swift` | 持久发件箱：定时、失败、不确定状态 |
| `Sources/Notifier.swift` | 系统通知与 Dock 角标 |
| `Sources/Design.swift` | Aurora 设计令牌与通用视图 |
| `Sources/RootView.swift` / `SidebarView.swift` / `MessageListView.swift` / `ReaderView.swift` | 三栏界面 |
| `Sources/ComposeWindow.swift` / `WebHTMLComposer.swift` | 撰写窗、WebKit 富文本编辑器、地址 chip、定时发送 |
| `Sources/SettingsView.swift` | 设置与本机草稿窗 |
| `Tests/` | 独立测试入口（`TestMain.swift`、`APIHarness.swift`）与 `Tests/Suite/` 全部回归测试，不参与正式 App 编译 |

## 数据流

1. **启动**：读取偏好与 SQLite → 先显示缓存列表 → 逐账号 `ready()` 后 `discover()` 拉取文件夹。
2. **列表**：按当前范围逐账号取 Inbox / 文件夹 / 标签 / 搜索页，写入 `messageStore` 与缓存，再本地合并会话、置顶优先、时间倒序。
3. **阅读**：先读正文缓存；未命中时经账号会话取 `details` / `content` / `attachmentinfo` / `header`，写入缓存；正文在独立禁脚本视图渲染。
4. **操作**：`MailAction` → 按账号分组 → `updatemessage`；成功后更新本地状态，失败只提示，不伪造。
5. **发送**：`OutboxItem` 先落盘并冻结来源与 RFC 引用，再获取上传配置、上传、提交；取得有效邮件 ID 后才清理队列内容，失败/不确定保留待人工处理。

## 存储与安全

- `~/Library/Application Support/Mail Lite/Native/`：`preferences.json`、`mail-cache.sqlite`、`drafts/<uuid>/`、`outbox/<id>/`；目录 `0700`、文件 `0600`。
- 账号 Cookie 由 WebKit 数据存储管理；CSRF 只从会话读取，不持久化到偏好。
- 邮件正文：非持久、禁脚本、无 preload；`default-src 'none'`，图片仅 `data:` / `mail-inline:`（外部图片需显式开启）。
- 附件保存：系统保存面板；写入 `com.apple.quarantine`；单附件 25 MB 上限。
- 退出：刷新并保存草稿、取消刷新、关闭登录窗；发送/同步进行中阻止退出。

## 构建、测试与发布后清理

```sh
bash native/test.sh         # 运行 API、原生核心与 SMTP 隔离测试
MAIL_LITE_EXTENDED_TESTS=1 bash native/test.sh  # 额外检查发件、同步及 AppKit/WebKit 流程
bash native/build.sh        # 构建 dist/<version>/Mail Lite.app 并调用 test.sh 校验
bash native/package-dmg.sh  # 生成 dist/Mail-Lite-<version>-arm64.dmg
```

版本以仓库根目录的 `package.json` 为准。打包前会校验准备好的应用，旧版产物不会被当成当前版本。

安装最新版本并生成对应 DMG 后，可运行 `python3 native/cleanup.py`（建议先 `--dry-run` 预览）将旧构建与历史安装包移至废纸篓并注销旧应用启动登记。


## 本机 MCP 与凭据

- MCP 默认关闭。旧版本升级后也需要在「设置 → MCP」生成或保存令牌，再手动启用；旧配置中的草稿、修改权限不会自动继续开放。
- 只支持本机客户端。HTTP 客户端使用显示的回环地址，并设置 Authorization 为 Bearer 加空格及令牌；网页不能直接调用。使用 stdio 的本机客户端在服务器配置的 env 中设置 MAIL_LITE_MCP_TOKEN。设置只储存令牌校验值。「复制配置」会包含真实令牌，勿转发或提交到仓库；重新打开设置后，可输入原令牌或生成新令牌来再次复制。
- 草稿、改状态分别确认开启；不提供自动发送。附件默认不落地，只有明确要求保存时才创建 15 分钟有效的私有临时文件，最多保留 10 份，每份不超过 25 MiB。关闭 MCP 会清除其临时副本；原邮件不受影响。
- 邮箱密码、Zoho 刷新凭据和手填 Zoho 应用密钥由应用的本机加密凭据库保存，不是系统钥匙串。短期访问令牌仅保存在内存。已有 Zoho 应用密钥只在写入凭据库成功后才从旧设置清除。
- 移除账号会清理本机登录凭据和缓存；账号有本机草稿或未处理的发件箱记录时会先要求处理，绝不默默丢弃。它不会删除服务端邮件或撤销服务端授权。
