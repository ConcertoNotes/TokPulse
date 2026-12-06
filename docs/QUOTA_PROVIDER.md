# QUOTA_PROVIDER — 订阅额度数据源

额度与本地 Token 统计是两个系统。本文件只讨论账号级订阅额度。实现：`StatusLineIntegration.swift`、
`DesktopAndCodexDetectors.swift`、`ProcessRunner.swift (CodexAppServer)`、`QuotaAggregator.swift`。

## 1. 数据源评估

| 来源 | 受支持？ | 是否接触凭据 | 是否消耗额度 | 结论 |
|---|---|---|---|---|
| Claude Code status line `rate_limits.five_hour / seven_day`（`used_percentage` 0–100，`resets_at` epoch 秒） | **官方文档** | 否 | 否（随正常使用推送） | **主来源**（需用户同意安装） |
| `rate_limits.spend_limit`（apps gateway） | 官方文档 | 否 | 否 | 只作为"gateway"标记，**绝不显示为订阅额度** |
| Claude Desktop `plan-usage-history.json` | 非公开格式，但为本机官方客户端写出的非机密百分比 | 否 | 否 | 只读降级来源，明确标注来源、时间、无重置时间 |
| `codex app-server` → `account/read`、`account/rateLimits/read` | 官方 CLI 提供给 IDE 的 JSON-RPC 接口（标为 experimental） | 否（由 Codex 自己处理认证） | 否 | Codex 主动查询来源，仅 ChatGPT 登录时调用 |
| Codex 会话日志 `token_count.rate_limits.{primary,secondary}` | 官方客户端写出的日志 | 否 | 否 | 事件驱动补充来源；API 模式下全为 null（本机实测） |
| `api.anthropic.com/api/oauth/usage` + Keychain OAuth token | **非公开**，需读取 token | 是 | 否 | **拒绝** |
| claude.ai 网页接口 + 浏览器 Cookie | 非公开 | 是 | 否 | **拒绝** |
| `chatgpt.com/backend-api/wham/usage` + auth.json token | 非公开 | 是 | 否 | **拒绝** |
| 发送测试对话 / PTY 运行 `/usage` | — | — | 可能 | **拒绝** |
| `~/.claude.json` `cachedUsageUtilization` | 非公开内部缓存，字段名混淆 | 否 | 否 | 未采用（不稳定），记录在案 |

## 2. Claude Code 状态栏集成

- **默认关闭**。设置窗口中每个配置目录一行"启用…"，弹窗逐条说明会修改什么；用户点"同意并启用"后才写入。
- 安装：
  1. 完整备份 `settings.json` 到 `TOKPULSE/backups/`；
  2. 若已有 `statusLine` 且不是 TOKPULSE 的，将原对象存入 `statusline-chain.json`；
  3. 仅替换 `statusLine.command` 为 `'<app>/Contents/MacOS/tokpulse-statusline' --config-dir '<dir>'`，保留 `padding / refreshInterval` 等字段及其他所有设置；
  4. 重复安装是幂等的，不会串联自己。
- 辅助程序每次被 Claude Code 调用时：读 stdin → 只取白名单字段 → 原子写 `statusline/<sha256(session)[0..8]>.json` → 把**原始 stdin 原样**交给用户原命令（`/bin/sh -c`），透传 stdout 和退出码；收到 SIGTERM（Claude Code 取消过期刷新）时同时终止子命令。
- 卸载：若当前命令仍是 TOKPULSE 的 → 恢复原对象（没有原对象则删除键）；若用户已自行改掉 → 不触碰其 settings，仅清理串联记录。
- 局限（如实）：项目级 `.claude/settings.json` 自带 `statusLine` 时会覆盖用户级配置，那些项目里不会产生捕获；`rate_limits` 只在会话的首个 API 响应之后出现。

## 3. 账号合并（`QuotaAggregator.claudeAccounts`）

| 场景 | 行为 |
|---|---|
| A：Code 与 Desktop 同账号（UUID 匹配，组织一致） | 合并为一张卡片，`clients=[Code, Desktop]`；每个窗口取最新观测；更早观测中尚未到期的 `resets_at` 继承给更新的观测；额度只算一次 |
| B：Code 为 API 模式，Desktop 官方 | Code 无额度卡片（只显示 API 模式标识 + Token/费用）；Desktop 独立卡片 |
| C：不同官方账号 | 两张卡片 + 胶囊切换（"Code" / "Desktop"）；未匹配的账号不借用对方身份信息 |
| D：只有 Desktop | Desktop 卡片；无本地记录时显示未连接说明与官方用量页入口 |
| 身份不可靠 | 不合并 |

多个 Claude Code 配置目录登录同一账号 → 同一额度池，合并。

## 4. 时效与诚实展示

- 每个窗口携带 `observedAt` 与 `source`；卡片底部显示"来源 · 更新于 X 分钟前"，超过 6 小时标为琥珀色"过期"图标。
- 倒计时由本地时间计算（面板可见时每 30 s 刷新一次 TimelineView），不请求服务器。
- `resets_at` 已过而尚无新观测 → 显示"等待更新"、进度条清空、**不**假设回到 100%，并且不参与健康颜色计算。
- 健康颜色只使用 12 小时内、未过重置点的窗口；没有则灰色。

## 5. 刷新策略

后台刷新频率可在设置中选择：**仅手动 / 2 / 5（默认）/ 15 / 30 分钟**。它只影响需要主动查询或轮询的来源；Claude Code 额度是推送的，不受影响。

| 来源 | 触发 |
|---|---|
| 状态栏捕获（Claude Code） | FSEvents（文件写入即触发，2 s 合并），无轮询；Claude Code 每次回复后推送 |
| Desktop 本地记录 | 面板打开 + 后台心跳（按设置频率；"仅手动"时 15 min）比较 mtime |
| Codex app-server | 后台按设置频率；面板打开时缓存超过 min(设置频率, 5 min) 才刷新；"仅手动"时只有刷新按钮会查询；手动刷新 30 s 节流；失败 2ⁿ 分钟退避（上限 30 min）；离线暂停；休眠暂停，唤醒后校验 |
| Codex 会话日志 | 随日志增量解析 |

Codex `account/rateLimits/read` 在非 ChatGPT 认证下返回 `"chatgpt authentication required to read rate limits"`（本机实测），此时计入退避且不显示额度。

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
