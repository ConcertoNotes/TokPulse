# ARCHITECTURE — 序脉 TOKPULSE

> 极致轻量、常驻后台的 AI 健康监控组件。用户不"打开"它，只在需要时悬停（macOS）或点击（Windows）图标查看。

## 0. 审查结论（本轮修订）

- 工程目录在本轮开始时为**空**，不存在上一版代码或开发计划可供删减。因此本轮直接按"轻量化健康面板"定位从零实现，**没有**引入任何大型主窗口、侧边栏、项目管理后台、多账号管理系统。
- 参考项目（均为 MIT 许可，已阅读源码与 LICENSE）：
  - `nanvon/cc-bar`、`steipete/CodexBar`：认证状态识别、额度数据模型、缓存/调度/退避思路。**未采用**其核心额度获取方式：
    - 读取 Keychain/`.credentials.json` 中的 OAuth access token 并调用非公开的 `api.anthropic.com/api/oauth/usage`；
    - 解密 Claude Desktop 的 Electron safeStorage token 缓存 / 浏览器 Cookie；
    - 自行刷新 OAuth refresh token；
    - 伪装 User-Agent、PTY 抓取 `/usage`。
    这些均违反本产品"只用受支持数据源、不接触凭据"的约束。
  - `ryoppippi/ccusage`：本地 JSONL 解析、去重键、缓存计费、长上下文分档、Codex 累计值→增量的规则。TOKPULSE 用 Swift / C# 重新实现，并额外实现了 ccusage 没有的**字节偏移增量读取**和**文件系统事件监听**。
- 没有 Fork 任何参考项目代码。

## 1. 两套完全独立的数据系统

```
                 ┌────────────── QuotaProvider（账号级订阅额度）──────────────┐
                 │  Claude Code   status line rate_limits（官方文档字段）      │
 官方事件/按需 ─▶ │  Claude Desktop 本地 plan-usage-history.json（只读百分比）  │──┐
                 │  Codex          codex app-server account/rateLimits/read   │  │
                 │                 会话日志 token_count.rate_limits            │  │   MonitorSnapshot
                 └───────────────────────────────────────────────────────────┘  ├─▶ (protocol/snapshot.schema.json)
                 ┌────────────── UsageProvider（本机 Token / API 等值费用）────┐  │      │
 文件系统事件 ──▶ │  本地客户端会话，或用户导入的 Cursor 用量 CSV              │──┘      ▼
                 │  增量读取 → 去重 → 小时聚合（SQLite）→ 按需计价             │     Panel (SwiftUI / WinUI 3)
                 └───────────────────────────────────────────────────────────┘
```

- **QuotaProvider 永远不会用 Token 数量推算额度**；UsageProvider 也不会读额度数据。
- Claude 和 Codex 的认证检测决定何时展示账号额度卡片。Kimi、Gemini、Copilot 和 Antigravity 的额度由 `ClientQuotaQuery` 调用官方客户端。共享的 `client-quota.mjs` 把客户端响应转换为百分比、剩余数量与重置时间，面板按所选来源异步查询并在内存保留读数。
- `ClientUsageIngestor` 在后台读取新增来源的日志和只读数据库。用量按产生记录的工具归属，模型标价沿用共享价格表。Cursor CSV 仅导入计量字段，数据库以记录标识或行指纹去重。

## 2. 进程模型

| 平台 | 常驻进程 | 按需子进程（短命） |
|---|---|---|
| macOS | `TokPulse`（单进程，AppKit + SwiftUI） | `claude auth status`（≈0.2 s，启动/配置变化时，≥10 s 节流）；`codex app-server`（仅 ChatGPT 登录时，≥5 min 缓存 + 指数退避） |
| Windows | `TokPulse.exe`（单进程：Win32 PetWindow + WinUI 3 面板） | 同上 |
| 两者 | — | `tokpulse-statusline`：由 Claude Code 自己在刷新状态栏时调用，默认安装（可逐目录关闭）；毫秒级退出 |

- 两端使用原生 UI。Kimi Code 的官方客户端在单次查询期间运行临时回环服务，返回额度后退出。
- **不保留共享 Rust 核心**：两端核心逻辑各约 1.5k 行，跨语言 FFI 会引入额外的构建链与常驻开销而没有实际复用价值。共享内容通过 `protocol/`（价格表、Schema、黄金测试样例）保证一致，两端测试断言相同的数值。

## 3. 目录结构

```
protocol/            共享数据协议：pricing.json、snapshot / statusline schema、golden fixtures
macos/
  Sources/TokPulseCore/   纯逻辑（无 AppKit）：Models, Pricing, UsageStore(SQLite), UsageParsers,
                          UsageIngestor, FileWatcher(FSEvents), ClaudeAuthDetector, DesktopAndCodexDetectors,
                          StatusLineIntegration, QuotaAggregator, ProcessRunner(+CodexAppServer), MonitorEngine
  Sources/TokPulse/       菜单栏应用：StatusItemController(NSStatusItem+NSTrackingArea+NSPanel), Panel/Overview/
                          Billing/Settings 视图, BrandIcon
  Sources/tokpulse-statusline/  状态栏辅助程序（仅 Foundation）
  Sources/tokpulse-cli/   诊断：打印与面板相同的快照 JSON
  Tests/                  XCTest（认证判定表、去重、增量、计价、安装/恢复、Code / Desktop 分卡、默认开启策略）
  scripts/build-app.sh    产出 dist/TokPulse.app
windows/
  src/TokPulse.Core/      C# 端口（net8.0，可在任意 OS 测试）
  src/TokPulse.App/       WinUI 3 面板 + Win32 PetWindow + 托盘恢复入口
  src/TokPulse.StatusLine/ 状态栏辅助程序（C#，可 NativeAOT）
  tests/TokPulse.Core.Tests/  xUnit，复用 protocol/fixtures
docs/                ARCHITECTURE / AUTH_DETECTION / QUOTA_PROVIDER / UI_DESIGN / PERFORMANCE
```

## 4. 数据流与调度（EngineWorker）

1. 启动：读取上次快照缓存（面板立即可显示，带原始时间戳）→ 定位 `claude`/`codex` → 打开 SQLite → 认证检测 → 先发一次快照 → 增量扫描日志 → 再发快照 → 启动 FSEvents 与 5 分钟心跳。
2. FSEvents（2 s 合并延迟）：
   - `*.jsonl` 变化 → 1.5 s 去抖后只读变化文件的新增字节；
   - `settings*.json / .credentials.json / auth.json / config.toml / .claude.json` → 2 s 去抖重跑认证检测（≥10 s 节流）→ **登录状态变化后界面自动更新**；
   - `TOKPULSE/statusline/` → 只重算快照（不启动任何子进程）。
3. 心跳 5 min（60 s leeway，可被系统合并唤醒）：检查少数单文件 mtime（Desktop 配置/记录、`~/.claude.json`、托管配置）+ Codex 在线额度（如适用）。
4. 面板打开：先显示缓存；Codex 在线额度超过 5 min 才异步刷新。
5. 手动刷新：30 s 节流；仍遵守退避。
6. 休眠：挂起计时器；唤醒后 3 s 重新校验一次全部数据。离线：暂停 `codex app-server` 查询（NWPathMonitor）。
7. 快照只在内容变化时替换，SwiftUI 不会在空闲时重绘；面板关闭时整棵视图树被释放。

## 5. 本地存储（只保存必要数据）

`~/Library/Application Support/TOKPULSE/`（Windows：`%LOCALAPPDATA%\TOKPULSE\`）

| 文件 | 内容 |
|---|---|
| `usage.sqlite` | 小时×模型的 Token 聚合；文件读取偏移；64 位去重哈希。**无对话内容、无凭据** |
| `quota-cache.json` | 最近一次 `MonitorSnapshot`（脱敏邮箱、额度百分比、时间戳） |
| `statusline/*.json` | 白名单状态栏捕获（见 schema），14 天后自动删除 |
| `statusline-chain.json` | 用户原有 statusLine 配置（用于串联与恢复） |
| `backups/` | 修改 settings.json 前的完整备份 |
| `settings.json` | TOKPULSE 自身偏好 |

## 6. 已实现 / 未实现（如实）

| 能力 | 状态 |
|---|---|
| macOS 菜单栏悬停面板、点击固定、Esc、外部点击关闭、多显示器 | 已实现并在本机运行 |
| Claude Code 认证判定（8 种状态） | 已实现，单元测试覆盖判定表 |
| Claude Code 订阅额度 | 由默认开启的状态栏集成接收官方 `rate_limits`；关闭或尚未推送时显示"尚无额度数据"与官方用量页入口 |
| Claude Desktop 额度 | 读取 Desktop 自身写入的本地百分比记录（无重置时间），并清楚标注来源与时间 |
| Codex 订阅额度 | `codex app-server`（ChatGPT 登录时）+ 会话日志 `rate_limits`；本机为 API 模式，未能实测订阅数据 |
| 模型专项额度 | 数据模型与 UI 动态支持任意窗口；当前官方受支持来源仅提供 5h / 7d |
| Windows | 代码已实现；本机为 macOS，**未能在 Windows 上构建与运行验证**（见 PERFORMANCE.md） |
