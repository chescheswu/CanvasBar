# CanvasBar

macOS 菜单栏上的 Canvas（LMS）课程助手：自动把课程材料同步到本地、追踪 DDL、一键直达课程页面 —— 不用再每天开浏览器翻 Canvas。

<p align="center"><img src="Assets/icon-preview.png" width="120" alt="CanvasBar icon"></p>

纯 Swift 模块化实现，零第三方依赖，无 Dock 图标（纯菜单栏形态）。默认适配 PolyU Canvas，其他学校 / 自建 Canvas 实例可在偏好设置里修改域名。

## v3.0 亮点

- **零常驻 WebKit 内存（总占用 ~30 MB 级）**：全部同步、心跳与下载迁移至纯原生 `URLSession` + `Codable` 引擎，本地 Cookie 镜像持久化；`WKWebView` 仅在需要 SSO 登录时按需拉起、用完即焚。
- **双模式认证**：默认支持内嵌 SSO（含 ADFS/SAML 自动跳转与钥匙串填充）；同时支持在「偏好设置 → 账号与站点」填入可选 **Canvas Access Token**，一次配置永久免过期。
- **六源并发抓取**：并发扫描 `Modules ∪ Announcements ∪ Pages ∪ Files ∪ Assignments ∪ Syllabus`；对仅在 Files 区出现的装饰性小图（`<500KB`）默认过滤。
- **自动分类 + 护笔记更新**：
  - 新增课件按来源语义自动归入子目录（`Module 名 / Assignments / Announcements / Pages`），**绝不移动或改动已有本地文件**；偏好设置可随时切回平铺。
  - 检测到远端课件更新时：本地未修改则无缝更新；若本地已有批注/修改，则**保留旧版**并将新版另存为 `原名 (新版 MM-DD).ext`。
- **精简原生菜单与 SF Symbols**：
  - 全面采用系统 SF Symbols 图标、原生分组标题与未读角标；状态栏图标实时反馈同步中与会话过期状态。
  - **文件单击直开**：点击文件直接用默认 App 打开并消除单文件未读；按住 `Option (⌥)` 展开「打开方式 / Finder 显示」；按住 `Command (⌘)` 直接在 Finder 中显示。
- **独立偏好设置窗**：统一管理开机自启、同步频率、域名、账号/Token、课程开关与显示短名、过滤策略、系统通知与手动 DDL 增删改。
- **主动通知与事件调度**：支持新课件摘要、DDL 临近（24h/3h）及会话过期原生系统通知；监听系统唤醒、网络恢复与跨零点刷新，并支持每日后台静默检查更新。

## 构建与测试（开发者）

环境要求：macOS 13+，Xcode Command Line Tools（`xcode-select --install`）。

```bash
swift test     # 运行核心逻辑单元测试（CanvasBarCoreTests）
./build.sh     # 编译 → .build/CanvasBar.app（本机架构）
./package.sh   # 发布打包 → dist/CanvasBar-<版本>-universal.zip（arm64 + x86_64）
```

支持可选环境变量 `CODESIGN_IDENTITY` 指定本地签名证书（避免每次更新重弹文稿/钥匙串授权），未设置时默认使用 ad-hoc 签名（`-`）。

## 数据位置

- 配置与状态：`~/Library/Application Support/CanvasBar/`（`config.json` / `state.json` / `manifest.json` / `links.json` / `session-cookies.json`）
- 同步目录：`~/Documents/Canvas 同步/` —— 应用的唯一写入边界，只增不删，不碰其他目录

## License

[MIT](LICENSE)
