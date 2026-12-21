# Updraft 设计规范 v1

> 目标：像一个出自大厂的原生 Mac 应用，安静、克制、精确。不是 demo。
> 基线是 Apple Human Interface Guidelines（macOS 15）。本文只规定 Updraft 在 HIG 之上的取舍。
> 所有数值都写在 `Sources/DesignSystem/`，**代码里不允许出现裸数字颜色、字号、间距和时长**（几何计算除外）。

## 1. 原则

1. **原生优先**：系统材质（vibrancy）、SF Pro、SF Symbols、系统控件。不自造控件，不画假阴影。
2. **安静**：Updraft 常驻在别的应用上面。默认只占屏幕顶部一枚胶囊，其余界面按需出现、用完就走。不抢焦点，不弹模态。
3. **一个强调色**：品牌色 Updraft 青只用于"Updraft 正在做事"的信号：光标、描边、聆听状态。按钮和开关用系统强调色，跟随用户设置。
4. **状态可读**：任何时候都能一眼看出 Updraft 在干什么：待机、在听、思考、说话、操作。颜色之外，必须同时有文字或图形。
5. **可信**：有后果的操作必须由用户确认。确认卡片要说清**谁、要对什么、做什么**，并且模型、CUA 和合成事件都无法替用户点击。
6. **对齐**：所有布局都落在 4 pt 网格上，用 stack 或约束排版，不手写 frame 坐标。

## 2. 令牌（Tokens）

### 2.1 间距：4 pt 网格
| 名称 | 值 | 用途 |
|---|---|---|
| `xxs` | 2 | 图标和文字的微调 |
| `xs` | 4 | 同组元素之间 |
| `s` | 8 | 控件内边距、图标和标签之间 |
| `m` | 12 | 卡片内边距（紧凑） |
| `l` | 16 | 卡片内边距、分组之间 |
| `xl` | 20 | 窗口内容边距 |
| `xxl` | 24 | 区块之间 |
| `xxxl` | 32 | 引导页大区块 |

### 2.2 圆角
| 名称 | 值 | 用途 |
|---|---|---|
| `control` | 6 | 按钮、输入框 |
| `card` | 12 | 卡片、Toast、确认卡片 |
| `window` | 16 | 浮动面板 |
| `capsule` | 高度的一半 | HUD 胶囊、标签 |

一律用连续曲率圆角（`cornerCurve = .continuous`）。

### 2.3 字体（SF Pro，系统字体，支持动态字号）
| 名称 | 规格 | 用途 |
|---|---|---|
| `largeTitle` | 26 / bold | 引导页标题 |
| `title` | 17 / semibold | 窗口区块标题、确认卡片标题 |
| `headline` | 13 / semibold | 列表行标题、按钮 |
| `body` | 13 / regular | 正文 |
| `callout` | 12 / regular | 卡片说明、Toast 正文 |
| `caption` | 11 / regular | 辅助说明、计数 |
| `mono` | 12 / medium 等宽数字 | 计时、计数 |

中文与英文、数字之间留一个空格（例如"Codex 执行器"、"后台 2 个"）。

### 2.4 颜色：语义角色，自动适配浅色/深色
| 角色 | 浅色 | 深色 | 用途 |
|---|---|---|---|
| `brand` | #0FA3A0 | #3BE0D2 | Updraft 正在行动：代理光标、屏幕描边、聆听 |
| `brandInk` | #062A30 | #062A30 | 代理光标内芯 |
| `textPrimary` | labelColor | labelColor | |
| `textSecondary` | secondaryLabelColor | secondaryLabelColor | |
| `separator` | separatorColor | separatorColor | |
| `status.standby` | systemGray | systemGray | 待机 |
| `status.listening` | brand | brand | 在听 |
| `status.thinking` | systemIndigo | systemIndigo | 思考中 |
| `status.speaking` | brand | brand | 说话中 |
| `status.acting` | systemBlue | systemBlue | 正在操作界面 |
| `danger` | systemRed | systemRed | 停止、拒绝、失败 |
| `warning` | systemOrange | systemOrange | 需要注意 |
| `success` | systemGreen | systemGreen | 完成 |

规则：
- 浮层背景一律用材质，不用纯色：HUD 和 Toast 用 `.hudWindow`，确认卡片用 `.popover`，窗口侧栏用 `.sidebar`。
- 描边用 `separator`。只有"正在行动"时才用 `brand`。
- 文字在材质上用 vibrancy（primary 或 secondary label）。

### 2.5 阴影（只用于浮在别的应用之上的面板）
| 名称 | 规格 |
|---|---|
| `float` | 黑色 18%，模糊半径 16，y 偏移 −4 |
| `lift` | 黑色 28%，模糊半径 28，y 偏移 −10（确认卡片） |

### 2.6 动效
| 名称 | 值 | 用途 |
|---|---|---|
| `fast` | 0.12 s easeOut | 高亮、按下 |
| `standard` | 0.20 s easeInOut | 出现、消失、尺寸变化 |
| `slow` | 0.32 s easeInOut | 描边呼吸、引导页切换 |
| `spring` | response 0.30，阻尼 0.86 | 光标飞行、HUD 伸缩 |

- 出现：透明度 0→1，同时缩放 0.96→1。消失：透明度 1→0，不缩放。
- **"减弱动态效果"打开时**：所有位移和缩放改成淡入淡出，光标直接瞬移，描边不呼吸。
- 动画只做表现，不能阻塞执行：CUA 不等动画（见 r22）。

## 3. 组件

### 3.1 HUD 胶囊（屏幕顶部居中，距菜单栏下沿 8 pt）
- 高 36，左右内边距 12，圆角为胶囊，材质 `.hudWindow`，阴影 `float`，1 px `separator` 描边。
- 内容从左到右：状态指示（8 pt 圆点；在听和说话时换成 3 根随音量跳动的竖条）→ 状态文字（`headline`）→ 可选的后台任务计数（`caption` + SF Symbol `square.stack`，没有任务时隐藏）→ 停止按钮（SF Symbol `stop.fill`，24×24 圆形，`danger` 15% 底色，只在非待机时出现）。
- 宽度随内容变化（spring 动画），最小 120，最大 360。
- 状态文案：待机 / 在听 / 思考中 / 说话中 / 正在操作 ‹应用名›。
- 待机时缩成一枚 28×28 的圆形，只显示状态点，悬停时展开。可以拖动，位置会记住。

### 3.2 Toast
- 出现在 HUD 正下方 8 pt，最大宽度 420，正文最多 3 行（`callout`），超出部分截断。
- 左侧 16 pt SF Symbol 表示类型：信息 `info.circle`（secondary）、成功 `checkmark.circle.fill`（success）、警告 `exclamationmark.triangle.fill`（warning）、错误 `xmark.octagon.fill`（danger）。
- 停留时间 = 2.5 s + 每 10 个字 1 s，上限 8 s。鼠标悬停时暂停计时。同时最多 1 条，新的替换旧的。
- 文案：先说结果，再说怎么办。不加感叹号，句末不加句号。

### 3.3 确认卡片（取代 NSAlert）
- 不抢焦点的面板（non-activating），出现在 HUD 下方，宽 380，材质 `.popover`，圆角 `card`，阴影 `lift`。
- 结构：发起方图标 + 标题（`title`，例如「Codex 想要运行命令」）→ 说明（`callout`，最多 6 行，可展开）→ 目标标签行（应用、路径）→ 按钮行，右对齐：「拒绝」（次要）和「允许」（主要；高危时改用 `danger` 样式，并且要按住 1 秒才生效）。
- 键盘：卡片获得键盘焦点前不响应任何键。不支持用回车默认允许。
- **防代点**：拒绝 accessibility 的按下动作（`accessibilityPerformPress` 返回 false）；只接受来源进程号为 0 的鼠标事件（硬件事件）。Updraft 自己的 CUA 和其他程序合成的点击都无效。
- 超时（默认 120 s）按拒绝处理，最后 10 s 显示倒计时。

### 3.4 代理光标（r22 已做，下面是调整）
- 颜色改用 `brand` 和 `brandInk`，浅色和深色背景上都要能看清（白色 1.5 pt 外描边保留）。
- 飞行用 `spring`。点击波纹 0.32 s。失败时闪 `danger`。
- 遵守"减弱动态效果"。

### 3.5 屏幕描边（Updraft 在看、在操作时）
- 屏幕四边内侧 `brand` 渐变，宽 16，最外沿透明度 0.55；`slow` 呼吸（0.55 ↔ 0.35）。减弱动态效果时不呼吸。

### 3.6 菜单栏菜单
- 图标：SF Symbol（模板图像），不用 emoji。待机时为线框，活跃时为实心。
- 结构：
  1. 状态行（不可点）：「待机中 · ChatGPT 订阅」
  2. 「唤醒」⌃⌥Space ／ 「停止」
  3. ——
  4. 「后台任务」▸ 子菜单列出任务和状态（没有任务时置灰：「没有后台任务」）
  5. 「暂停聆听」（勾选状态）
  6. ——
  7. 「设置…」⌘,
  8. 「关于 Updraft」
  9. 「退出 Updraft」⌘Q
- 设置项（模型、Key、回声消除、权限）一律放进设置窗口，不放菜单。

### 3.7 设置窗口（SwiftUI，`Form` + `.grouped`）
- 工具栏分页（与系统设置风格一致），宽 560，高度随内容。
- 分页：
  - **通用**：开机启动、唤醒快捷键、唤醒词开关、HUD 位置。
  - **模型**：实时模型选择（卡片单选：ChatGPT 订阅 / 兼容 API / MOSS-Live / OpenAI Realtime，每张卡片显示可用状态）、API 地址、模型名、Key（安全输入框，存钥匙串）、「测试连接」按钮。
  - **语音**：识别语言、朗读声音（试听）、回声消除（自动 / 始终开启 / 关闭，附当前输出设备）、插话灵敏度。
  - **执行器**：默认执行器（Codex / Claude Code / dsh），工作区路径。
  - **权限**：四项权限的状态行（图标 + 名称 + 一句用途 + 状态标签 + 「打开设置」按钮），实时刷新。
  - **隐私**：预录缓冲时长、黑名单应用、清空缓冲。
- 改动即时保存。需要重启才能生效的项，在该项下方显示一行 `caption` 提示和一个「立即重启」按钮。

### 3.8 首次启动引导
- 一个 640×480 窗口，3 步：欢迎 → 授权（一项一项来：说明用途，点按钮唤起系统弹窗或打开系统设置，授予后自动打勾，进入下一项）→ 选模型并试说一句。
- 底部步进点和「继续」按钮。随时可以跳过，之后在设置里也能完成。

## 4. 文案规范
- 称呼用户为"你"，Updraft 自称"我"（语音）或不称呼（界面）。
- 按钮用动词，2–4 个字：允许、拒绝、打开设置、重试、测试连接。
- 错误：发生了什么 + 你可以怎么做。例如「麦克风没有响应。可以先用 ⌃⌥Space 唤醒，我每 30 秒会重试一次」。
- 不出现内部术语：缓冲 → 预录，provider → 模型，CUA → 操作界面，VP → 回声消除。
- 全角中文标点；中英文、数字之间加空格；不用感叹号；状态文字不加句号。

## 5. 无障碍
- 所有图标按钮都有 accessibility label。HUD 状态变化时发出 accessibility 公告。
- 对比度：文字至少 4.5:1；`brand` 在浅色背景上用深的那一档。
- 跟随系统设置：动态字号（窗口内）、减弱动态效果、增强对比度（加粗描边）、减少透明度（材质改为纯色 `windowBackgroundColor`）。

## 6. 验收
- 每个组件都要有离屏渲染截图：浅色和深色各一张，`--render-ui` 输出到 `build/ui/`。
- 用 4 pt 网格叠加检查对齐；同一类元素在不同界面中的尺寸、间距要一致。
