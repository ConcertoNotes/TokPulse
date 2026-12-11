# UI_DESIGN — 交互与视觉

| 概览（本机场景 B：Claude Code 第三方 API + Desktop 官方 Pro） | 早期账单视图 |
|---|---|
| ![overview](images/macos-panel-overview.png) | ![billing](images/macos-panel-billing.png) |

## 1. 设计语言

- Apple Liquid Glass：容器是系统玻璃材质（macOS 26+ `NSGlassEffectView.regular`），内容卡使用独立底色和细描边，标题、图表和图例之间用细线分隔。
- TOKPULSE 的小鸟标志由 `public/logo.png` 生成。来源选择器和额度卡使用各工具的官方标志，两端共用随包分发的图片。素材出处见 [ProviderIcons/README.md](../macos/Sources/TokPulse/Resources/ProviderIcons/README.md)。
- 强调色：珊瑚橙 `#DE7658`（标签、费用）。用量摘要采用深紫底色与粒子波纹。
- 健康色取自 logo 栖木：绿 `#4F9E6E`（剩余 > 30%）、琥珀 `#F0A83B`（10–30%）、橙红 `#E0543B`（< 10%）、灰（离线/未知/无可靠数据/旧数据）。
- **紧凑**：面板宽 320 逻辑像素，最高 620（且不超过屏幕可用高度），头部 / 切换栏 / 页脚固定，中间内容超出时在面板内滚动；圆角 22，卡片圆角 14。

## 2. 信息结构（两端一致）

```
顶部     logo 圆角块 · 随时段变化的问候语（如"今天也在创造未来 / 每一枚 Token 都有价值"）· 刷新
第二层   同一个来源选择器贯穿两页，用量可选「全部来源 · 合计」
第三层   额度 / 用量，右侧显示认证模式、套餐或日期
额度     Claude / Codex 账号卡（脱敏邮箱、套餐、来源客户端、窗口进度条、倒计时与更新时间）
         Kimi / Gemini / Copilot / Antigravity 额度窗口、重置时间和连接状态
         登录过期：琥珀色提示卡"官方账号登录已过期 / 上次额度快照已失效…本地用量统计不受影响"
         API 模式：额度区域整块移除 → "第三方 API · 100.71.*.* · 自定义渠道"卡片（绿点）
         "今日本机 Token 消耗"大数字 · API 等值费用 · 输入缓存命中率 · 输入/缓存读取/缓存写入/输出 · 模型分布
用量     范围切换：今日（按小时）/ 7 天（默认）/ 30 天 / 按月 / 自定义（最多连续 366 天，1–2 天按小时）
         深紫粒子胶囊显示所选时段的用量和 API 等值费用，打开用量页时持续流动，遵循系统减弱动态效果设置
         趋势可切换 Token / 费用。Token 柱按输入、缓存读、缓存写、输出堆叠，悬停查看时段数值
         近 13 周活动热图（点日期查看每小时用量）· 模型排行 · 时段明细 · 每月汇总（按月视图）
         Cursor 来源提供 CSV 导入入口，其他新增来源从本地会话记录更新
额度条   下方迷你历史曲线 + 预测文字（"按当前速度约 2 小时 10 分后用完，早于重置 · 约 12.0%/小时" / "重置前不会用完" /
         "近期用量平稳" / "数据较旧，暂不预测"），只用真实观测
底部     当前来源的更新时间、重置等待、离线或同步失败状态 · 设置
```

- 多账号（场景 C）：账号卡上方出现 "Code / Desktop" 小胶囊，单选切换；不提供账号管理后台。
- 无额度数据时（官方模式但状态栏尚未推送 / 被关闭）：卡片显示原因 + "打开官方用量页面"，不显示空白进度条，不显示 100%。
- 重置时间已过而无新数据：显示"等待更新"，进度条清空。
- 读数超过 `freshFor`（5 小时窗口 30 分钟，每周 3 小时）：数值变灰，标"X 分钟前读数"；超过 3 倍后健康色不使用它。Desktop 来源的重置时间处显示"Desktop 不记录重置时间"。
- 设置窗口：健康阈值、项目目录扫描开关、状态栏集成（默认开启，逐目录开关，关闭即原样恢复）、Codex 在线查询、登录启动、数据目录、退出。

## 3. macOS 交互（AppKit + SwiftUI）

| 需求 | 实现 |
|---|---|
| 菜单栏 | 小鸟 logo（彩色）+ 可选的简短今日 Token（如 `196.4M`，全部来源合计，设置中可关闭）+ logo 右下角 6 pt 健康点 |
| 悬停 180 ms 展开 | 按钮上的 `NSTrackingArea`。注意 owner 不是 NSView，回调必须声明为 `@objc(mouseEntered:)` / `@objc(mouseExited:)`（否则 Swift 导出为 `mouseEnteredWith:`，悬停永远不会触发——首版即此 bug，已修复并在调试日志中自检） |
| 往下移进面板、在面板里点击 | 不会消失：面板外包 `TrackingContainer`，关闭计时器触发时再检查鼠标是否在图标（含与面板之间的空隙）或面板内 |
| 离开即消失 | 鼠标离开图标和面板 350 ms 后关闭，**没有固定模式** |
| 点击图标 | 立即打开 / 关闭；关闭后在鼠标离开图标前不会被悬停重新打开；右键菜单（设置/刷新/退出） |
| Esc 关闭 | 在面板里点击过后面板成为 key（非激活面板，不激活应用），`cancelOperation` + 本地 keyDown 监听 |
| 点击外部关闭 | `NSEvent.addGlobalMonitorForEvents(.leftMouseDown/.rightMouseDown)` —— 鼠标事件全局监听**不需要辅助功能权限** |
| 不抢焦点 | `NSPanel` `[.borderless, .nonactivatingPanel]`，`orderFrontRegardless`，悬停打开从不成为 key；`canBecomeMain = false` |
| 首次展开 < 150 ms | 启动 3 s 后在屏幕外预渲染一次面板（付掉 SwiftUI/Charts 首次使用开销），实测首次 58 ms |
| 多显示器 | 以状态项所在 `NSScreen.visibleFrame` 定位与夹取 |
| 无 Dock 图标 | `LSUIElement` + `.accessory` |
| 非传统右键菜单 | 自绘玻璃面板；系统菜单仅用于右键的"设置/退出" |
| 材质 | macOS 26+：`NSGlassEffectView(style: .regular, cornerRadius: 22)`；更早系统：`NSVisualEffectView(.popover, behindWindow)` |
| 资源释放 | 隐藏时 `contentView = nil`，整棵 SwiftUI 树（含 Charts、TimelineView）被销毁；SQLite 页缓存 `sqlite3_db_release_memory` |
| 状态变化动画 | 健康点 0.35 s 淡出淡入一次；无常驻动画 |

## 4. Windows 交互（WinUI 3 + Win32）

![宠物四种状态（浅/深背景）](images/windows-pet-states.png)

| 需求 | 实现 |
|---|---|
| PetWindow 48 DIP（40–64 可调） | 白色圆角底座 + 小鸟 logo + 右下角健康点；Win32 `WS_POPUP` + `WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE`；`PetRenderer`（纯 C#，内嵌 256 px 原始 RGBA logo，3×3 超采样）生成位图后 `UpdateLayeredWindow(ULW_ALPHA)` |
| 透明区域不挡下层应用 | 逐像素 alpha 分层窗口：alpha=0 的像素不参与命中测试（单元测试断言四角 alpha=0） |
| 不占任务栏 / 不在 Alt+Tab | `WS_EX_TOOLWINDOW` |
| 不抢焦点 | `WS_EX_NOACTIVATE` + `WM_MOUSEACTIVATE → MA_NOACTIVATE` |
| 点击与拖动区分 | 按下记录位置，超过 `SM_CXDRAG/SM_CYDRAG` 才进入拖动；松开未拖动才算点击 |
| 边缘吸附 / 保存位置 | 松开时距工作区边缘 < 24 DIP 吸附；坐标写入 settings；启动时验证仍在某个显示器上 |
| DPI / 多显示器 | 进程 PerMonitorV2；`WM_DPICHANGED` 用新 DPI 重绘；`WM_DISPLAYCHANGE` 重新校验位置 |
| 全屏自动隐藏 | `SetWinEventHook(EVENT_SYSTEM_FOREGROUND)` + 前台窗口覆盖整个显示器判断，辅以 `SHQueryUserNotificationState`（D3D 全屏 / 演示模式）；事件驱动，无轮询 |
| 点击反馈 / 状态动画 | 140 ms 轻微挤压、300 ms 健康点颜色渐变，用 16 ms 计时器播放后立即 `KillTimer`；无常驻高帧率动画、无 WebView |
| HealthPanelWindow | WinUI 3 `Window` + `DesktopAcrylicBackdrop`（系统合成，不截取桌面）+ 顶部白色高光渐变；`OverlappedPresenter.CreateForToolWindow()`，无标题栏、不可缩放、置顶；`AppWindow.IsShownInSwitchers = false`；DWM 圆角 |
| 展开方向 / 尺寸 | 宽 320 DIP、最高 620 DIP（中间内容滚动）；优先在宠物右侧（空间不足则左侧），优先向下展开（不足则向上），夹取到 `DisplayArea.WorkArea` |
| 点击外部关闭 / Esc / 键盘 | `Activated(Deactivated)` 关闭；Esc；打开时激活面板以便键盘操作（宠物点击不会使面板失活，避免"点宠物关闭又重开"） |
| 资源释放 | 隐藏时清空视觉树，`PanelContent.Detach()` 停止倒计时计时器 |
| 托盘 | 仅在用户隐藏宠物后出现，单击恢复 |
| 右键宠物 | 刷新 / 设置 / 隐藏宠物 / 退出 |

WinUI 3 透明置顶窗口兼容性：WinUI 3 `Window` 无法做到逐像素透明 + 命中穿透，因此宠物按需求允许的方案使用独立 Win32 分层窗口；面板仍为 WinUI 3。两者同一线程、同一消息循环、同一进程。
