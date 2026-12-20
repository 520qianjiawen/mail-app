# Mail Lite

原生 macOS Zoho Mail 客户端，基于 Swift、SwiftUI、AppKit 与系统 WebKit 构建（macOS 14+、Apple Silicon），不含 Electron、Node 或 Chromium。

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
- 应用包：`dist/<version>/Mail Lite.app`
- 安装镜像：`dist/Mail-Lite-<version>-arm64.dmg`

测试源码与夹具数据已全部隔离在 `native/Tests/` 目录中，仅在执行 `npm test` 时通过独立测试二进制编译运行，不会打包进正式的 `Mail Lite.app`。

## 发布说明

- 当前 `native/build.sh` 默认使用本地 ad-hoc 签名（`codesign --force --sign -`）供本机开发与测试。对外发布前需配置正式反向域名 Bundle ID、Developer ID / Apple Distribution 证书、Hardened Runtime、Entitlements 与 Apple 公证。
- 详细架构、模块职责、发件通道与历史版本记录见 [native/README.md](native/README.md)。
