# Atlas Mail

原生 macOS Zoho Mail 客户端，基于 Swift、SwiftUI、AppKit 与系统 WebKit 构建（macOS 14+、Apple Silicon），不含 Electron、Node 或 Chromium。

## 公司分析录入

在 Atlas CRM 的询盘详情点击「公司分析录入」，首次在面板中配置兼容 Chat Completions 的 HTTPS API 地址、模型 ID 和 API Key；也可从 Atlas Mail 设置 → AI API 进入；应用内的 AI 功能共用此配置。输入 URL 可以是基础地址（如 `https://api.openai.com/v1`）或完整的 `/chat/completions` 地址。

只有点击「发送资料并分析」才会把界面列出的公司字段及手动提供的证据提交给配置的服务。不发送邮件正文、原始附件或完整邮箱地址，不会批量处理或自动联网调查。核对并编辑分析后点击「录入 CRM」，才会保存分析和补入空字段，不覆盖已有公司资料。API Key 仅保存在本机 macOS 钥匙串，不随 CRM 备份导出。

## AI 写回复

在原有回复或回复全部的写信窗口点「AI 写回复」。输入语言、语气和要点，可展开核对并勾选当前会话最近的收件和已发邮件摘录。只在点击「生成回复」时发送已勾选的摘录、主题和要求；附件和地址栏不会提交。结果可以修改，点击「插入正文」才放到已有正文、签名和引用之前，不会改变收件人或触发发送。它和公司分析共用「设置 → AI API」。

## 核心特性

- **多账号独立会话**：支持跨地区（国际、中国、欧洲、印度、日本等）同时登录多个 Zoho 邮箱，每账号使用独立持久 `WKWebsiteDataStore`，互不共享 Cookie 与本地存储。
- **三栏原生界面**：侧栏（智能邮箱 / 账号 / 文件夹 / 标签）、会话合并列表、独立禁脚本阅读器与富文本撰写窗口（支持内联回复与独立弹窗）。
- **离线缓存与可靠发件箱**：SQLite 本地缓存邮件列表与正文（最近 200 封及手动离线固定邮件），发件箱落盘持久化并支持定时发送、失败重试与未确认状态人工核对。
- **安全与隐私边界**：正文渲染使用非持久、禁脚本、无 preload 的独立 WebKit 视图，默认阻止外部图片；附件经系统保存面板确认并写入 `com.apple.quarantine` 标记；本机数据目录权限 `0700`、文件 `0600`。
- **扩展能力**：邮件来源 IP 解析与离线 QQWry.Dat 归属地查询、列表来源国家标签、会话内 PDF/图片附件预览、自建邮件追踪服务对接、发送状态/退信诊断与自定义签名管理。

## 运行、测试与打包

```sh
npm start          # 构建并启动本地应用 (bash native/run.sh)
npm test           # 运行独立测试套件 (bash native/test.sh)
npm run package    # 构建正式 .app 并执行校验 (bash native/build.sh)
npm run package:dmg # 生成安装镜像 DMG (bash native/package-dmg.sh)
```

`package.json` 是构建和 DMG 的版本来源。先构建 `.app`，再生成 DMG；打包脚本会拒绝缺失或版本不符的应用包。

构建产物位于：
- 应用包：`dist/<version>/Atlas Mail.app`
- 安装镜像：`dist/Atlas-Mail-<version>-arm64.dmg`

测试源码与夹具数据已全部隔离在 `native/Tests/` 目录中，仅在执行 `npm test` 时通过独立测试二进制编译运行，不会打包进正式的 `Atlas Mail.app`。

## 发布说明

- 当前 `native/build.sh` 默认使用本地 ad-hoc 签名（`codesign --force --sign -`）供本机开发与测试。对外发布前需配置正式反向域名 Bundle ID、Developer ID / Apple Distribution 证书、Hardened Runtime、Entitlements 与 Apple 公证。
- 详细架构、模块职责、发件通道与历史版本记录见 [native/README.md](native/README.md)。
