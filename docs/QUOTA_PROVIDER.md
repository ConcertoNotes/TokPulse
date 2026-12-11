# QUOTA_PROVIDER — 订阅额度数据源

额度与本地 Token 统计是两个系统。本文件只讨论账号级订阅额度。实现：`StatusLineIntegration.swift`、
`DesktopAndCodexDetectors.swift`、`ProcessRunner.swift (CodexAppServer)`、`QuotaAggregator.swift`。

## 1. 数据源评估

| 来源 | 受支持？ | 是否接触凭据 | 是否消耗额度 | 结论 |
|---|---|---|---|---|
| Claude Code status line `rate_limits.five_hour / seven_day`（`used_percentage` 0–100，`resets_at` epoch 秒） | **官方文档** | 否 | 否（随正常使用推送） | **主来源**（默认安装，可逐目录关闭） |
| `rate_limits.spend_limit`（apps gateway） | 官方文档 | 否 | 否 | 只作为"gateway"标记，**绝不显示为订阅额度** |
| Claude Desktop `plan-usage-history.json` | 非公开格式，但为本机官方客户端写出的非机密百分比 | 否 | 否 | Desktop 卡片的唯一来源；只有百分比，**没有重置时间**；明确标注来源与读数时间 |
| `codex app-server` → `account/read`、`account/rateLimits/read` | 官方 CLI 提供给 IDE 的 JSON-RPC 接口（标为 experimental） | 否（由 Codex 自己处理认证） | 否 | Codex 主动查询来源，仅 ChatGPT 登录时调用 |
| Codex 会话日志 `token_count.rate_limits.{primary,secondary}` | 官方客户端写出的日志 | 否 | 否 | 事件驱动补充来源；API 模式下全为 null（本机实测） |
| [Kimi Code KAP](https://github.com/moonshotai/kimi-code/blob/main/packages/kap-server/schema/contract.txt) `GET /api/v1/oauth/usage` | 官方客户端的本机接口 | 客户端生成的临时回环连接授权 | 否 | 读取 5 小时、7 天及上游返回的月度窗口 |
| Gemini CLI 的 `CodeAssistServer.retrieveUserQuota` | 复用已安装客户端中供 `/stats model` 使用的代码 | 由 Gemini CLI 自行处理账号认证 | 否 | 读取每个模型的剩余量及重置时间 |
| [Copilot CLI](https://github.com/github/copilot-sdk/blob/main/docs/features/usage-and-billing.md) `account.getQuota` | 官方 SDK 的 JSON-RPC 方法 | 由 Copilot CLI 自行处理账号认证 | 否 | 读取账号额度，包括客户端明确标为不限量的项目 |
| [Antigravity CLI](https://antigravity.google/docs/cli/commands/usage/) `agy usage --json` | 官方命令（1.5.22+） | 由 Antigravity CLI 自行处理账号认证 | 否 | 读取命令返回的模型组额度 |
| `api.anthropic.com/api/oauth/usage` + Keychain OAuth token | **非公开**，需读取 token | 是 | 否 | **拒绝** |
| claude.ai 网页接口 + 浏览器 Cookie | 非公开 | 是 | 否 | **拒绝** |
| `chatgpt.com/backend-api/wham/usage` + auth.json token | 非公开 | 是 | 否 | **拒绝** |
| 发送测试对话 / PTY 运行 `/usage` | — | — | 可能 | **拒绝** |
| `~/.claude.json` `cachedUsageUtilization` | 非公开内部缓存，字段名混淆 | 否 | 否 | 未采用（不稳定），记录在案 |

## 2. Claude Code 状态栏集成

- **默认开启**。App 启动及检测到新的配置目录时，对每个已存在、且用户未关闭的配置目录自动安装（`StatusLineInstaller.ensureDefault`）。设置窗口中每个配置目录一个开关；关闭会原样恢复，并记入 `statusLineOptOut`，之后不再自动安装。
- 不抢占：如果安装后其他程序（例如 Orca）或用户换掉了 TOKPULSE 的命令（状态 `replaced`），不会自动改回，只在设置里提示，可手动重新打开。
- App 被移动后自动更新辅助程序路径；从 DMG 或被系统转移（AppTranslocation）的副本运行时不安装。
- CLI（`tokpulse-cli`）从不自动安装。
- 安装：
  1. 完整备份 `settings.json` 到 `TOKPULSE/backups/`；
  2. 若已有 `statusLine` 且不是 TOKPULSE 的，将原对象存入 `statusline-chain.json`；
  3. 仅替换 `statusLine.command` 为 `'<app>/Contents/MacOS/tokpulse-statusline' --config-dir '<dir>'`，保留 `padding / refreshInterval` 等字段及其他所有设置；
  4. 重复安装是幂等的，不会串联自己。
- 辅助程序每次被 Claude Code 调用时：读 stdin → 只取白名单字段 → 原子写 `statusline/<sha256(session)[0..8]>.json` → 把**原始 stdin 原样**交给用户原命令（`/bin/sh -c`），透传 stdout 和退出码；收到 SIGTERM（Claude Code 取消过期刷新）时同时终止子命令。
- 卸载：若当前命令仍是 TOKPULSE 的 → 恢复原对象（没有原对象则删除键）；若用户已自行改掉 → 不触碰其 settings，仅清理串联记录。
- 局限（如实）：项目级 `.claude/settings.json` 自带 `statusLine` 时会覆盖用户级配置，那些项目里不会产生捕获；`rate_limits` 只在会话的首个 API 响应之后出现。

## 3. 账号与卡片（`QuotaAggregator.claudeAccounts`）

Claude Code 与 Claude Desktop **始终分开检查、分开展示**，即使登录的是同一个账号，也不互相合并、不借用对方的数值或重置时间。

| 场景 | 行为 |
|---|---|
| A：Code 与 Desktop 都是官方账号 | 两张卡片 + 胶囊切换（"Code" / "Desktop"）；Code 卡片用状态栏推送，Desktop 卡片用本地记录；同一账号时 Desktop 卡片只借用脱敏邮箱和套餐标签 |
| B：Code 为 API 模式，Desktop 官方 | Code 无额度卡片（只显示 API 模式标识 + Token/费用）；Desktop 独立卡片 |
| C：不同官方账号 | 同 A；未可靠匹配的账号不借用对方身份信息 |
| D：只有 Desktop | Desktop 卡片；无本地记录时显示未连接说明与官方用量页入口 |
| 两者都是 API | 不显示额度区域，只显示第三方 API / 按量计费标识 |

多个 Claude Code 配置目录只有在账号 UUID 可靠匹配时才合并。macOS 不再从旧 `oauthAccount` 补齐 Code 身份；无法确认账号 UUID 时，当前配置目录展示最新会话的额度，历史按会话隔离。旧版错误归属的历史不会迁移到新的卡片。

### Claude Desktop 本地记录的局限（实测于 Desktop 18.35363.2）

- 每条记录只有 `t`、`org`、`u.fh`（5 小时已用 %）、`u.sd`（每周已用 %），**没有重置时间**，所以 Desktop 卡片显示"Desktop 不记录重置时间"。
- Desktop 只有在 24 小时内用过菜单栏 Claude 图标里的用量托盘（点"刷新"）时才每 15 分钟记一次；否则每次启动只记一条，然后在日志里写 `background poll paused: tray not opened recently`。
- TOKPULSE 读取 `config.json` 的 `planUsageLastTrayOpenAt`（非机密时间戳）判断原因：读数超过 20 分钟时，提示"Desktop 已暂停后台记录：点菜单栏 Claude 图标 →「刷新」"或"Desktop 未运行时不会更新"。

## 4. 时效与诚实展示

- 每个窗口携带 `observedAt` 与 `source`；卡片底部显示"来源 · 更新于 X 分钟前"。
- macOS 面板底部只报告当前选中的提供方和 Code/Desktop 卡片的时效。Desktop 的旧缓存不会让刚同步的 Code 卡片显示“17 小时前”。Code 标注“随回复同步”，刷新按钮只重新读取已有数据，不能强制上游产生新读数。
- 读数是否还代表当前（`QuotaWindow.freshFor`）：5 小时及更短的窗口 30 分钟，每周窗口 3 小时。超过后数值变灰、标"X 分钟前读数"，卡片底部变琥珀色，面板底部显示"额度为 X 分钟前的读数 · 非实时"，不再显示"实时更新"。
- 倒计时由本地时间计算（面板可见时每 30 s 刷新一次 TimelineView），不请求服务器。
- `resets_at` 已过而尚无新观测 → 显示"等待更新"、进度条清空、**不**假设回到 100%，并且不参与健康颜色计算。
- 健康颜色只使用未过重置点、且不超过 3 × `freshFor`（5 小时窗口 90 分钟，每周 9 小时）的窗口；没有则灰色。低额度通知只使用未变灰的读数。

## 5. 刷新策略

后台刷新频率可在设置中选择：**仅手动 / 2 / 5（默认）/ 15 / 30 分钟**。它只影响需要主动查询或轮询的来源；Claude Code 额度是推送的，不受影响。

| 来源 | 触发 |
|---|---|
| 状态栏捕获（Claude Code） | FSEvents（文件写入即触发，2 s 合并），无轮询；Claude Code 每次回复后推送 |
| Desktop 本地记录 | 面板打开 + 后台心跳（按设置频率；"仅手动"时 15 min）比较 mtime |
| Codex app-server | 后台按设置频率查询。先通过 `account/read` 确认 ChatGPT 登录，再读取各额度池。会话日志以额度池 ID 归属，登录变更会使旧读数失效 |
| Codex 会话日志 | 随日志增量解析 |
| Kimi Code、Gemini CLI、Copilot CLI、Antigravity CLI | 后台按设置频率查询，读数仅在当前进程缓存。额度监控与面板的开关及当前来源无关 |

- 在线来源各自调度，默认每 5 分钟查询。进入「仅手动」后关闭主动查询；Claude Code 的状态栏推送仍然生效。
- 网络恢复、系统唤醒或跨过重置时间时触发补查；同一来源两次查询至少间隔 30 秒。暂时失败时重试间隔从 60 秒指数递增，最大为当前设置的刷新间隔。
- 查询失败时，保留上次读数的原始时间并标灰；退出登录后清除读数。只使用当前的可靠百分比读数参与整体健康状态与阈值通知。

## 7. 额度历史、用完预测与低额度通知

- **历史**：每次刷新把各窗口的观测值（百分比 + 时间 + 重置时间 + 来源）写入本地 `quota_samples` 表（同一秒去重，保留 35 天）。Claude Desktop 自带的 `plan-usage-history.json` 样本会导入作为历史（本机有 83 条真实样本）。面板中每个额度条下方显示迷你曲线：5 小时窗口显示当前窗口期内的点，每周窗口显示近 7 天。
- **预测**（`QuotaForecaster`，两端相同）：
  1. 只取当前窗口期的点：已知 `resets_at` 时取 `[resets_at − 窗口长度, resets_at]`；不知道时（Desktop 记录）以最后一次 ≥ 5 个百分点的下降视为重置；
  2. 最新观测过旧（5 小时窗口 > 30 min、每周窗口 > 6 h）或已过重置点 → **不预测**（"数据较旧，暂不预测"）；
  3. 取最近 90 min（每周 24 h）的点做最小二乘线性拟合，至少 2 点且跨度 ≥ 10 min（每周 ≥ 1 h），否则不显示；
  4. 斜率 < 0.05 个百分点/小时 → "近期用量平稳"；否则算出用完时间，与重置时间比较给出"约 X 后用完，早于重置"或"重置前不会用完"，并显示速率（%/小时）。
  预测永远基于额度观测本身，不用 Token 数推算。
- **低额度通知**（可关闭）：同一窗口在同一个重置周期内，变琥珀时通知一次、变红时再通知一次；只使用 1 小时内、未过重置点的可靠数据；API 模式永不通知。macOS 使用 UserNotifications（首次需要时请求授权，用户拒绝则静默），Windows 使用 Windows App SDK AppNotification。通知状态保存在 `alert-state.json`。

## 8. 时间范围用量查询

用量按 UTC 整点小时聚合存储，查询时按本地时区分桶（`UsageQuery.range`，两端相同）：账单页提供 **今日（按小时）/ 7 天 / 30 天 / 按月 / 自定义**；自定义区间 ≤ 2 天按小时、否则按天，最长 366 天。每个桶都会补零，图表横轴稳定；同时给出活跃桶数、均值、峰值和模型分布。费用一律按官方 API 标价折算。

注：小时桶以 UTC 整点划分，对非整点时区（如 UTC+5:30）按小时查看时会有半小时的错位；按天汇总不受影响。

## 6. 套餐与窗口

- 套餐标签只来自客户端报告（`organizationType`、`subscriptionType`、`planType`、`plan_type`）并做文字美化；不存在任何"套餐 → 额度大小"的映射表。
- 窗口是动态集合：状态栏捕获保存 `rate_limits` 下除 `spend_limit` 外的所有窗口键；Codex 根据 `window_minutes` 生成标签。没有的窗口不显示。
