# PERFORMANCE — 轻量化指标与实测

> 只记录实际测得的数值。未能测量的项目明确标注"未测"。

## 1. 目标

| 指标 | macOS 目标 | Windows 目标 |
|---|---|---|
| 常驻内存（整个进程树） | < 50 MB | < 80 MB |
| 空闲 CPU | ≈ 0 | ≈ 0 |
| 面板展开响应 | < 150 ms | < 150 ms |
| 后台持续动画 | 无 | 无 |
| 面板关闭后 | 释放渲染资源 | 释放渲染资源 |

## 2. macOS 实测（2026-12-06，Mac mini arm64，macOS 27.2.1，release 构建，真实数据）

测试方法：`macos/scripts/perf.sh`（启动 `dist/TokPulse.app`，自动在 +20 s 打开面板、+30 s 关闭、+40 s 再开、+45 s 关闭；用 `footprint` 统计进程及其全部子进程的 `phys_footprint`，同时记录 RSS 与 CPU）。本机数据量：Claude 日志 1.1 GB / 271 文件，Codex 日志 742 MB / 489 文件。

最新一次（加入额度历史/预测、时间范围查询、通知后）：进程树 phys_footprint 面板隐藏 26 MB、打开 26 MB、关闭后 34–36 MB；空闲 60 s CPU 时间 0.01 s；面板展开首次 50.8 ms、之后 48.3 ms。

上一版（紧凑 320 pt 面板 + logo + 启动后屏幕外预热）：

| 时刻 | phys_footprint（进程树） | RSS | CPU | 子进程 |
|---|---|---|---|---|
| 启动 15 s，面板隐藏（已预热） | **25.0 MB** | 85 MB | 0.0 % | 0 |
| 面板打开 | **25.0 MB** | 84 MB | 0.0 % | 0 |
| 面板关闭后 | 31.0 MB | 96 MB | 0.2 % | 0 |
| 关闭后空闲 30 s | 31.0 MB | 90 MB | 0.0 % | 0 |
| 空闲 60 s 累计 CPU 时间 | **0.00 s** | | | |

| 面板展开耗时（从触发到内容布局完成） | 首次 **57.9 ms**，之后 **41.5 ms** |
|---|---|

（未预热时实测首次展开 167.6 ms，超过 150 ms 目标，因此加入预热；代价是常驻内存从约 15 MB 起步变为约 25 MB 起步，与打开过一次面板后的稳定值相同。）

说明：
- `phys_footprint` 即"活动监视器 → 内存"列口径；RSS 包含与系统共享的框架页（SwiftUI/AppKit），不代表独占内存，两者均列出。
- 面板关闭后 footprint 未完全回到 15 MB：SwiftUI/Charts 的类型元数据与字体缓存在首次使用后常驻（约 14 MB），视图树本身已释放（每次打开都会重建，第二次打开更快即是证据）。
- 首次全量索引（数据库为空时）：1.33 GB 日志 4.35 s 解析完成，峰值 RSS 50 MB（`tokpulse-cli usage`，`/usr/bin/time -l`）。之后仅增量读取新增字节。
- `claude auth status` 单次 0.19 s，仅在启动、配置文件变化（≥10 s 节流）、手动刷新时运行；`codex app-server` 单次 ≈0.35 s，本机为 API 模式所以从不运行。
- 状态栏辅助程序端到端（含串联用户原命令）≈ 96 ms，Claude Code 本身对状态栏有 300 ms 去抖。

## 3. 统计准确性验证

- Claude：与 `ccusage daily --mode calculate` 逐日比对 2026-12-01…05，输入/输出/缓存写/缓存读 token 与费用完全一致（12-06 的微小差异来自正在写入的会话）。
- Codex：12-01、12-02、12-04、12-05 与 ccusage 一致；12-03 ccusage 多计 gpt-6-astra 约 4.25 亿缓存读取 token。用独立 Python 逐行累加 `last_token_usage`（跳过累计值未变化的重复事件）得到 16,363,553，与 TOKPULSE 完全一致，差异来自 ccusage 的 fork/压缩启发式。
- Swift 与 C# 两套实现对全部历史数据从零建库：Claude 24,431 次请求、Codex 2,761 次请求，各类 token 总量**逐项相同**。
- 黄金样例：两端测试断言相同的 token 与费用（`protocol/README.md`）。

## 4. 单元测试

| 套件 | 结果 |
|---|---|
| macOS `swift test`（TokPulseCoreTests，含预测 / 通知 / 时间范围） | 39 / 39 通过 |
| Windows Core + 宠物渲染（xUnit，在 macOS 上用 .NET 8 运行，2026-12-08） | 45 / 45 通过 |

## 5. Windows（**未在 Windows 上实测**）

本开发环境为 macOS，无法运行 WinUI 3 / Win32 程序。已完成的验证：

- `TokPulse.Core`、`TokPulse.Cli`、`TokPulse.StatusLine`：在 macOS 上编译、测试并对真实数据运行（结果与 Swift 一致）。
- `TokPulse.Win32`（PetWindow / 托盘 / 全屏检测）：`EnableWindowsTargeting` 交叉编译通过；`PetRenderer` 在 macOS 上单元测试并导出预览图。
- `TokPulse.App`（WinUI 3）：全部 C# 代码针对 Windows App SDK 1.8.260921001 参考程序集编译通过（0 错误）。唯一未执行的是仅 Windows 可用的 `MakePri.exe` / XAML 编译器步骤。

2026-12-08 设置窗口 / 状态栏修正验证：

- 新增 8 个路径回归用例，覆盖状态栏捕获 → 认证 → 额度展示、不同配置目录隔离、关闭偏好的保留、原状态栏串联与恢复，以及无效路径。修正前的主分支运行这些用例时 6 个失败，修正后全部通过。
- Windows 设置窗口改为先挂载根布局、再调整尺寸，并在 `Loaded` 后构建表单；从面板打开设置时延后到下一次 UI 调度。设置页使用实体背景，加载失败显示重试入口，并在 `%LOCALAPPDATA%\TOKPULSE\settings-error.log` 保存最近一次错误。
- 上述设置窗口通过 C# 交叉编译，**尚未在 Windows 实机验证白屏消失**。需在 Windows 11 上验证首次打开、关闭后重新打开、滚动到状态栏开关，以及关闭集成后重启仍保持关闭。
- 已发布的 `v0.1.2` 不包含主分支的默认开启逻辑。验证默认开启需要使用包含后续提交的新构建；已有 Claude Code 会话也需在配置生效后产生一次回复，才能提供额度数据。

待在 Windows 上执行（`windows/scripts/build.ps1` 后运行 `windows/scripts/perf.ps1`，统计进程树 WorkingSet 与 Private Bytes）：

| 指标 | 结果 |
|---|---|
| 常驻内存（面板隐藏） | 未测 |
| 面板打开 / 关闭后 | 未测 |
| 空闲 CPU | 未测 |
| 面板展开耗时 | 未测 |

**WinUI 3 与 WPF 的取舍**：需求要求若 Windows App SDK 常驻开销明显，则实际比较 WPF + Win32 + Acrylic 方案。由于无法在本环境测量，这一比较**尚未进行**。架构已为此预留：宠物（Win32）、核心（Core）与面板完全解耦，面板只消费 `MonitorSnapshot`，替换为 WPF 面板只需重写 `HealthPanelWindow` / `PanelContent` 两个文件。建议在 Windows 上先运行 `perf.ps1`：若面板隐藏时进程树工作集超过 80 MB，再实现 WPF 面板对比。

## 6. 轻量化约束落实

| 约束 | 落实 |
|---|---|
| 禁止 Electron / 网页后台 / WebView | 无 |
| 禁止无必要的本地 HTTP 服务 | 无任何监听端口 |
| 禁止大量第三方 UI 框架 | macOS：零第三方依赖（系统 SQLite、SwiftUI、Charts）；Windows：仅 Windows App SDK + Microsoft.Data.Sqlite |
| 禁止后台反复启动重量级 CLI | 子进程仅按需、节流、退避；本机实测常驻期间子进程数为 0 |
| 禁止持续重扫全部历史日志 | FSEvents / FileSystemWatcher + 字节偏移增量读取；未变化文件按 (inode/创建时间, 大小) 跳过 |
| 禁止面板隐藏时渲染图表 | 隐藏即销毁视觉树 |
| 共享 Rust 核心 | 未保留（见 ARCHITECTURE.md §2） |
