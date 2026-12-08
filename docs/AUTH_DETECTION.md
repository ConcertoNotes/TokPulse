# AUTH_DETECTION — 认证模式识别

实现：`TokPulseCore/ClaudeAuthDetector.swift`（`ClaudeAuthResolver` 纯函数 + `ClaudeAuthCollector` 采集）、
`DesktopAndCodexDetectors.swift`。C# 端口：`TokPulse.Core/Auth/*`。

## 1. 原则

1. 优先使用官方结构化输出：`claude auth status`（JSON；`authMethod ∈ none | claude.ai | oauth_token | api_key | api_key_helper | third_party`，`apiProvider`，`configDirectory`，`loginExpiresAt`）。
2. **不能仅凭本地存在官方登录记录判断认证模式**：`~/.claude.json` 的 `oauthAccount` 可能是旧登录记录，不作为"正在使用官方订阅"的证据，也不能直接贴到当前 Code 会话上。CLI 不可用、且没有有效会话观测时结果为 `unknown`。
3. 不读取任何密钥值：环境变量与 settings 只记录"是否存在"以及 `ANTHROPIC_BASE_URL` 的**主机名**（IPv4 打码为 `a.b.*.*`）。
4. 不执行 `apiKeyHelper` 或任何凭据辅助脚本；只记录"配置了 apiKeyHelper"。
5. 桌面端无法知道每个终端的真实环境 → 用状态栏辅助程序在**会话内部**观测（子进程继承了该会话真实生效的环境），无法确认时显示 `mixedMode` / `unknown`，绝不宣称"全部会话都在用官方账号"。

## 2. 采集的输入（每个 Claude Code 配置目录一份）

以下采集与身份修正规则以 macOS 实现为准。

| 输入 | 来源 | 说明 |
|---|---|---|
| CLI 状态 | `claude auth status`，cwd 为 TOKPULSE 数据目录（避免项目 settings 泄入），`CLAUDE_CONFIG_DIR` 指向目标目录；移除监控程序启动环境遗留的认证覆盖 | CLI 自己加载目标目录的 settings；终端的真实环境覆盖由会话内部的状态栏采集。否则从 API 环境启动监控程序，会把另一个普通终端的订阅误判为 API |
| settings 证据 | `<dir>/settings.json` → 企业托管 `/Library/Application Support/ClaudeCode/managed-settings.json`，按优先级覆盖 | 键：`ANTHROPIC_BASE_URL / ANTHROPIC_API_KEY / ANTHROPIC_AUTH_TOKEN / CLAUDE_CODE_USE_BEDROCK / _VERTEX / _FOUNDRY / CLAUDE_CODE_OAUTH_TOKEN`、`apiKeyHelper`；不把 TOKPULSE 自身的环境作为 Claude Code 配置 |
| 项目覆盖 | `~/.claude.json` 的 `projects` 列表 → 各项目 `.claude/settings.json`、`.claude/settings.local.json` | 只看是否定义了上述键；桌面/文稿/下载/iCloud 中的项目默认跳过（避免 macOS 隐私弹窗），可在设置中开启 |
| shell 覆盖 | `.zshrc/.zprofile/.zshenv/.bashrc/.bash_profile/.profile/fish config` 文本扫描 | 只记录变量名；同时从 `CLAUDE_CONFIG_DIR=...` 别名中发现额外配置目录（多账号） |
| 会话观测 | `TOKPULSE/statusline/*.json`（6 小时内视为活跃） | `rate_limits.five_hour/seven_day` 出现 ⇒ 该会话确为 claude.ai 订阅；`spend_limit` ⇒ apps gateway；env 标记 ⇒ API/云 |
| Code 身份 | 当前 `claude auth status` 的 `email`、`orgId`、`subscriptionType`，以及可选的 `accountUuid` | 不用历史 `oauthAccount` 补齐。实测 CLI 可同时返回当前 Team 套餐与旧 Pro 档案的邮箱/组织；套餐冲突且身份仍与旧档案一致时，只显示 Team、隐藏旧邮箱/UUID，并提示资料不一致 |
| 历史身份 | `<dir 对应的 .claude.json>.oauthAccount` | 仅保留作 Desktop 的可靠 UUID 匹配标签；不把 Code 的新套餐转贴到 Desktop 上 |

配置目录发现：默认 `~/.claude`、进程 `CLAUDE_CONFIG_DIR`、shell 别名中的 `CLAUDE_CONFIG_DIR=`、状态栏捕获中出现的目录。

## 3. 判定表（`ClaudeAuthResolver.resolve`）

按 Claude Code 官方认证优先级：

| 顺序 | 条件 | 结果 |
|---|---|---|
| 1 | `CLAUDE_CODE_USE_BEDROCK/VERTEX/FOUNDRY` 为真，或 CLI `apiProvider ≠ firstParty` | `cloudProvider`（显示服务商名） |
| 2 | `ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_API_KEY` / `apiKeyHelper` 存在 | base URL 非 `*.anthropic.com` → `thirdPartyApi`；否则 `officialApiKey` |
| 3 | 仅自定义 `ANTHROPIC_BASE_URL` | `thirdPartyApi` |
| 4 | CLI `authMethod=claude.ai` / `oauth_token`（无上述环境变量时即 `CLAUDE_CODE_OAUTH_TOKEN`） | `officialSubscription`；`loginExpiresAt` 已过 → `expired`；`loggedIn=false` → `loggedOut` |
| 5 | CLI `api_key` / `api_key_helper` | `officialApiKey` |
| 6 | CLI `none` | `loggedOut` |
| 7 | CLI 不可用 | `unknown`（即使有登录记录） |

然后叠加：

- **活跃会话**：观测到的模式集合 >1 → `mixedMode`；=1 且与配置结论不同 → `mixedMode`（说明终端环境与配置不同）；配置为 `unknown/loggedOut` 时采用观测值。置信度 `observed`。
- **项目覆盖** 存在且当前为官方订阅 → `mixedMode`（"N 个项目覆盖了认证方式"）。
- **shell 中导出认证变量** 且当前为官方订阅、无会话观测 → `mixedMode`（"终端环境变量可能覆盖官方订阅"）。

身份只在官方订阅参与时附带（`identity`）；无法确认身份时也可以展示匿名 Code 额度卡片。`recordIdentity` 仅用于给 UUID **可靠匹配**的 Claude Desktop 账号贴标签，绝不用于展示 API 模式下的历史官方账号额度。没有可靠账号 UUID 时，额度历史按会话隔离，避免同一配置目录下切换账号后混入另一个账号的曲线与预测。

## 4. Claude Desktop（独立检测）

- 安装：`/Applications/Claude.app` 或 `~/Library/Application Support/Claude` 存在（Windows `%APPDATA%\Claude`）。
- 登录：`config.json` 的 `lastKnownAccountUuid`（非机密明文标识）。**不读取** `oauth:tokenCache*`（加密 token）、Cookies、Keychain，不修改任何 Desktop 文件。
- 额度：Desktop 自己写的 `plan-usage-history.json`（`samples[].{t, org, u.fh, u.sd}`，百分比，无重置时间）。格式非公开，只读，UI 标注"Claude Desktop 本地记录 · 更新于 X"。
- 与 Claude Code 永不合并为一张卡片；仅当 `accountUuid` 相等且（若双方都有）`organizationUuid` 相等时，借用 Claude Code 登录记录里的脱敏邮箱和套餐标签。

## 5. Codex

| 条件 | 结果 |
|---|---|
| `config.toml` `model_provider` ≠ `openai`（读取 `[model_providers.<id>].base_url` 主机） | `thirdPartyApi` |
| `OPENAI_BASE_URL` 非 openai.com | `thirdPartyApi` |
| `codex app-server` `account/read` → `type=chatgpt` / `apiKey` | `officialSubscription` / `officialApiKey`（置信度 observed） |
| `auth.json` `auth_mode=chatgpt` 或仅有 ChatGPT tokens | `officialSubscription` |
| `auth.json` `OPENAI_API_KEY` 或环境变量 key | `officialApiKey` |
| 无 auth.json | `loggedOut` |
| 近期会话 `session_meta.model_provider` 与配置不同 | 官方订阅 → `mixedMode` |

`codex app-server` 仅在"可能是 ChatGPT 登录"时启动（API 模式从不调用）。Codex Desktop 与 CLI 共用 `CODEX_HOME`，通过 `/Applications/Codex.app` 或会话 `originator` 含 "Desktop" 检测，视为同一认证来源。

## 6. 运行时变化

FSEvents 监听配置目录与 `~/.codex`；`settings*.json`、`.credentials.json`、`auth.json`、`config.toml`、`.claude.json` 变化 → 2 s 去抖 → 重新判定 → 快照内容变化时 UI 立即更新。`~/.claude.json`、Desktop 配置在面板打开与 5 分钟心跳时比较 mtime。

macOS 每次收到状态栏捕获都会从已采集的配置输入重新运行完整判定，不再仅修改 `mode` 而遗漏身份、混合模式与说明。面板打开时，距上次身份查询超过 60 秒则再查询；后台心跳也校验身份，覆盖仅在系统凭据存储中发生的登录变更。

## 7. 本机实测（2026-12-06）

| 客户端 | 判定 | 证据 |
|---|---|---|
| Claude Code `~/.claude` | `thirdPartyApi`，`100.71.*.*` | settings `env` 含 `ANTHROPIC_AUTH_TOKEN` + 自定义 `ANTHROPIC_BASE_URL`；CLI `authMethod=oauth_token`；同时存在官方 Pro 登录记录（未被误判为官方） |
| Claude Desktop | `officialSubscription`（Pro） | `lastKnownAccountUuid` 与 Code 登录记录 UUID 一致 → 仅借用脱敏邮箱标签 |
| Codex CLI / Desktop | `thirdPartyApi`，`api.metajing.cn` | `model_provider=custom`；会话 `originator=Codex Desktop` |

即需求中的**场景 B**：Claude Code 只显示 Token 与费用；Desktop 官方额度在独立账号来源卡片中显示。
