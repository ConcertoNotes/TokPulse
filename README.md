# 序脉 TOKPULSE

极致轻量、常驻后台的 AI 健康监控组件。它监控 **Claude Code / Claude Desktop / OpenAI Codex CLI / Codex Desktop** 的官方订阅额度和本机 Token 用量。

- **macOS**：菜单栏是小鸟 logo + 简短今日 Token。鼠标悬停约 180 ms 展开紧凑的 Liquid Glass 面板（320 pt），移进面板操作不会消失，鼠标离开即关闭。
- **Windows**：48 DIP 桌面宠物（白色圆角底座上的小鸟 + 健康状态点），点击展开 Acrylic 玻璃面板，不占任务栏，不抢焦点。

产品 logo 源文件为 `public/logo.png`，修改后运行 `swift scripts/make-brand-assets.swift` 重新生成全部图标。

## 下载和更新

在 [GitHub Releases](https://github.com/ConcertoNotes/TokPulse/releases/latest) 下载 Mac 通用 DMG（Apple 芯片和 Intel）、Windows x64 安装程序或便携 ZIP。Mac 安装包采用临时签名，Windows 安装程序未签名。

应用启动后会自动检查更新。也可以在「设置 → 通用」或右键菜单选择「检查更新」。发现新版时会询问是否下载，确认后在浏览器打开对应的安装包。仓库为私有仓库，检查更新前请安装 GitHub CLI 并运行 `gh auth login`，使用有权访问该仓库的账号。浏览器下载也需要登录有权限的 GitHub 账号。

| 文档 | 内容 |
|---|---|
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | 两套独立数据系统、进程模型、目录结构、调度 |
| [docs/AUTH_DETECTION.md](docs/AUTH_DETECTION.md) | 8 种认证状态的判定表与证据来源 |
| [docs/QUOTA_PROVIDER.md](docs/QUOTA_PROVIDER.md) | 额度数据源评估（采用 / 拒绝）、Claude Code 与 Desktop 分开展示 |
| [docs/UI_DESIGN.md](docs/UI_DESIGN.md) | 交互与视觉规范、两端实现对照 |
| [docs/PERFORMANCE.md](docs/PERFORMANCE.md) | 实测内存 / CPU / 展开耗时、准确性校验 |
| [protocol/](protocol/) | 共享价格表、Schema、黄金样例 |

## 构建

### macOS 14+（构建需要 Xcode 26 或更新版本）

```bash
cd macos
swift test
./scripts/build-app.sh           # → macos/dist/TokPulse.app
./scripts/package-dmg.sh         # → 通用 DMG
open dist/TokPulse.app
./scripts/perf.sh                # 内存 / CPU / 展开耗时实测
dist/TokPulse.app/Contents/MacOS/tokpulse-cli snapshot   # 打印面板所用的完整快照 JSON
```

### Windows 10 1809+ / 11（.NET 8 SDK）

```powershell
cd windows
.\scripts\build.ps1              # 测试 + 发布 → windows\dist\TokPulse\TokPulse.exe
.\scripts\perf.ps1               # 进程树内存 / CPU 实测
```

WinUI 应用即使使用独立安装程序，也需要保留 `EnableMsixTooling=true` 来生成资源索引；`WindowsPackageType=None` 仍表示不生成 MSIX。GitHub Actions 会实际安装 Windows 安装包，打开、关闭并重新打开设置，检查控件和截图；失败时可下载 `Windows-settings-ui` 查看诊断。

### 发布新版

修改根目录的 `VERSION`，提交后推送同版本的 `v` 标签，例如 `v0.1.2`。GitHub Actions 在两个平台完成测试和打包后才发布 Release，并附上 `SHA256SUMS.txt`。

如需重新打包已有标签，在 Actions 的 Build and release 工作流中运行 Run workflow，并填写 `release_tag`。

## 隐私

- 不登录、不导入账号，不读取、不上传、不持久化任何 token、Cookie、API Key、Refresh Token。
- 不解密客户端凭据，不修改官方客户端的登录状态。
- 本地数据库只保存小时级 Token 聚合、模型名、文件读取偏移、去重哈希，邮箱一律脱敏。
- 状态栏集成默认开启（Claude Code 官方账号的实时额度来源），可在设置里逐目录关闭。修改前自动备份配置，原有状态栏命令会串联保留、照常运行；关闭时原样恢复。之后若其他程序换掉了 TOKPULSE 的状态栏命令，TOKPULSE 不会再抢回来。

## 许可与致谢

本项目的规则参考了以下 MIT 许可项目的公开源码，但没有复制它们的代码：

- [ryoppippi/ccusage](https://github.com/ryoppippi/ccusage)：JSONL 解析、去重、计价
- [nanvon/cc-bar](https://github.com/nanvon/cc-bar)、[steipete/CodexBar](https://github.com/steipete/CodexBar)：认证与额度数据模型、调度

这些项目使用的非公开额度接口和凭据读取方式，本项目均未采用，原因见 QUOTA_PROVIDER.md。
