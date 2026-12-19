# Updraft — 开源的 Mac 实时屏幕 Agent（设计初稿 v0.1）

> 目标：在 macOS 上做一个开源的 Skydive 类产品。
> Skydive = 实时音视频流交互 + CUA + 系统级全局 Overlay。
> 本项目额外做两件事：**待机/唤醒 + 预录缓冲（pre-roll）**、**交互与执行解耦**。
> 参考（只参考思路，不拷代码）：Freefall、Spacedive、OpenDive、Tandem、open-skydive(Rust)、dsh-moss-live、arXiv:2609.19334（全双工前端 + 后端委派）。

## 0. 已确认的事实（2026-12-20 实测/调研）

- 本机：macOS 27.0.1、Xcode 27.3、Swift 6.4。已装 `codex`（ChatGPT 订阅，默认 gpt-6.1-terra，可选 gpt-6.3-astra）、`claude`（Claude Code 2.1）。`dsh` 未安装，但有源码。
- **Codex 的 CUA 引擎**是一个独立 MCP 服务（`SkyComputerUseClient mcp`）。它的 10 个工具是：list_apps、get_app_state（截图 + AX 树）、click、perform_secondary_action、set_value、select_text、scroll、drag、press_key、type_text。
  外部进程能握手、能列工具，但调用工具会返回 `Sender process is not authenticated`，因为它校验调用方签名。
  ⇒ **想用 Codex 的 CUA，就把 Codex 整体当执行器**（`codex app-server` JSON-RPC / `codex exec`，用户的 ChatGPT 套餐计费），不要直接调这个二进制。
- **MOSS-Live 1.1**：WebSocket `/v1/realtime`，输入音频和视频流，输出音频和文本，原生全双工。自带**待机唤醒策略**（待机按 20% 计价）和异步任务 API。每个连接最长 60 分钟，最多 3 个并发。12-21 15:00 前免费。
- 其他实时模型：OpenAI Realtime、Gemini Live（含 duplex）、Qwen-Omni-Realtime。

## 1. 总体架构（对应用户的图）

```
用户与外部环境
   ⇅ 持续感知、即时反馈（麦克风 / 屏幕 / 扬声器 / Overlay）
┌──────────────── 实时交互层 Interaction ────────────────┐
│ RealtimeProvider(MOSS-Live / OpenAI RT / Gemini Live / │
│   级联: 本地VAD+STT → 任意LLM → TTS)                     │
│ Overlay 工具(point/circle/arrow/caption) · 快反射工具    │
└───────────────┬────────────────────────────────────────┘
                │ 意图(delegate/steer/cancel)  ⇅ 状态同步(进展/异常/需确认)
┌───────────────▼──────── 任务与状态管理 TaskHub ─────────┐
│ 任务注册表 · 状态机 · 事件总线 · 输入控制权(lease) ·     │
│ 播报策略(何时把进展说给用户) · 安全闸门 · 持久化          │
└──────┬─────────────────┬───────────────────┬───────────┘
  执行器 A           执行器 B             长期等待任务
 CodexExecutor     ClaudeCodeExecutor    Trigger(时间/文件/窗口/
 (app-server,      (claude -p stream-json  屏幕视觉规则/通知)
  含 Codex CUA)     + updraft-cua MCP)    → 事件触发唤醒
 DshExecutor  BuiltinCUAExecutor(任意模型 + 自研 CUA)
```

**核心原则：交互层只负责"听、看、说、指"，不做多步干活。** 多步任务一律委派给执行器。执行器在后台跑，交互层可以回到待机，任务不受影响。执行器的进展通过 TaskHub 回流，由**播报策略**决定是立即打断用户、等用户说完再说，还是只在 HUD 上静默显示。

### 1.1 快慢两条路径
- **快路径（反射）**：只有一步、目标明确的操作（"点这里""往下滚"）。由实时模型直接调用 CUA 原语，延迟目标 < 1 s。
- **慢路径（委派）**：多步、需要推理或会跑很久的任务。实时模型调用 `delegate_task(goal, context_pack, executor_hint)`，TaskHub 选执行器后派发。
- 实时模型能看到的工具（尽量少）：`delegate_task`、`steer_task(id, msg)`、`cancel_task(id)`、`list_tasks`、`overlay_*`、`cua_quick_*`、`confirm(id, yes/no)`、`go_standby`。

### 1.2 输入控制权（Input Lease）
- 鼠标和键盘只有一套，所以前台输入同一时刻只能有一个持有者。TaskHub 发放 lease，持有者可能是快路径或某个执行器。
- 只用辅助功能 API 的后台动作（AXPress、AXSetValue）不需要 lease，可以并行。
- 用户一动鼠标或键盘，就立即收回 lease 并暂停当前动作，与 Skydive 一致。连按两次 Esc 全部停止。

### 1.3 安全闸门（写在代码里，不靠提示词）
- 发送消息、删除、付款、提交表单、退出应用、关闭未保存窗口：先在 Overlay 上弹确认，用户口头说"好"或点击后才执行。
- 敏感应用黑名单（密码管理器、银行）：屏幕采集时**在本地对这些窗口打码**，再送给模型。Skydive 目前做不到这一点，是我们的差异点。

## 2. 待机 / 唤醒 / 预录缓冲（"高速摄像机"）

### 2.1 三种状态
| 状态 | 本地采集 | 上传云端 | 用户可见提示 |
|---|---|---|---|
| Off | 无 | 无 | 菜单栏灰色 |
| **Standby** | 麦克风 + 屏幕写进**内存环形缓冲**（不落盘）；本地 VAD + 唤醒检测 | 无（隐私模式），或 MOSS 云待机（可选，便宜但需上传） | 菜单栏呼吸点 "待机·本地缓冲中" |
| Active | 持续推流 | 音频持续；视频 1–2 fps，操作期间提到 5 fps | 屏幕边缘发光 + HUD 胶囊 |

Active 状态下，如果 N 秒（默认 20 s）没人说话、也没有任务需要用户，就自动回到 Standby。**后台任务不受影响。**

### 2.2 唤醒方式（越快越好）
1. 快捷键：双击 ⌥ 或按住 Fn（Push-to-talk）。最可靠，延迟为 0。
2. 唤醒词：本地 KWS（比如 "嘿 Updraft" 或自定义）。只在本地跑，不上传。
3. 点击菜单栏或 HUD。
4. 任务事件：执行器需要确认，或长期任务被触发时，TaskHub 可以主动唤醒（需用户开启）。
5. （可选）MOSS-Live 云待机唤醒策略。

### 2.3 预录缓冲 = 行车记录仪的"事前 N 秒"
- **音频**：16 kHz mono PCM16，环形缓冲 10 s，约 320 KB。用户说"嗯…这个表格帮我…嘿 Updraft"，唤醒前那半句也在缓冲里。
- **屏幕**：每 500 ms 一帧，缩到长边 1280，JPEG/HEIC 压缩后放进环形缓冲，保留最近 10 s。另外维护一个**变化关键帧**：画面差异超过阈值才记一张，最多保留最近 8 张，覆盖更长的时间。
- **语义时间线**（几乎零成本，可以保留 60 s）：前台应用切换、窗口标题、焦点元素、选中文本、剪贴板类型（不记内容）。
- **唤醒时打包成 context pack 注入会话**：
  1. 预录音频：如果 provider 接受快于实时的音频（OpenAI RT 可以），直接回放给它。如果 provider 要求按实时速率推送（MOSS），就先在本地转写（SpeechAnalyzer），以文本注入。
  2. 唤醒时刻的屏幕帧 + 2–3 张关键帧（"你刚才在看什么"）。
  3. 语义时间线摘要（"过去 30 s：Excel《Q4预算》→ 微信 → Excel，选中了 B2:B9"）。
- **隐私**：缓冲只在内存里，用完清零；暂停或锁屏立即清空；永远不写盘，除非用户主动"保存这段"。系统的麦克风/录屏指示灯会一直亮，界面上要明确说明"本地缓冲中，未上传"。

## 3. 模块划分（SwiftPM，单仓库）

| 模块 | 职责 | 主要负责人 |
|---|---|---|
| `UpdraftKit/RingBuffer` | 无锁/低锁环形缓冲（音频样本、帧、事件），快照导出 | **Codex** |
| `UpdraftKit/Capture` | ScreenCaptureKit 屏幕流（多显示器、窗口排除/打码）、AVAudioEngine 麦克风、帧差关键帧 | **Codex** |
| `UpdraftKit/CUA` | AX 树抓取 + 元素编号、CGEvent 点击/输入/滚动/拖拽、坐标换算（多屏、Retina）、MCP server 包装 `updraft-cua-mcp` | **Codex** |
| `UpdraftKit/Overlay` | 每块屏幕一个透明、鼠标穿透、全空间可见的 NSPanel；绘制 point/circle/arrow/caption/companion 光标；HUD 胶囊 | **Codex**（我给接口和视觉规格） |
| `UpdraftKit/Core` | TaskHub 状态机、事件总线、Input Lease、播报策略、安全闸门、配置/Keychain | **Claude** |
| `UpdraftKit/Realtime` | `RealtimeProvider` 协议 + MOSS-Live / OpenAI RT / Gemini Live 适配 + 级联兜底 | **Claude** |
| `UpdraftKit/Executors` | `Executor` 协议 + Codex(app-server) / Claude Code(stream-json) / dsh / Builtin 适配 | **Claude** |
| `Updraft.app` | 菜单栏应用、设置、权限引导、状态机装配 | Claude + Codex |

模型与订阅接入：
- 实时层：用户自己的 API key（MOSS / OpenAI / Google），存在 Keychain。
- 执行层：**直接复用用户已登录的 CLI 订阅**，即 Codex 的 ChatGPT 套餐、Claude Code 的 Claude 套餐、dsh 的 DeepSeek。另外支持任意 OpenAI 兼容 API 搭配自研 CUA。

## 4. 关键接口草案

```swift
protocol RealtimeProvider: AnyObject {
  var events: AsyncStream<RealtimeEvent> { get }   // transcript, audioOut, toolCall, turnEnd, error
  func connect(config: SessionConfig) async throws
  func sendAudio(_ pcm16: Data)                    // 16k mono
  func sendFrame(_ jpeg: Data, at: ContinuousClock.Instant)
  func injectContext(_ pack: ContextPack) async    // 唤醒时注入
  func injectNotice(_ text: String, priority: NoticePriority) async // 任务进展
  func sendToolResult(callID: String, _ json: Data) async
  func interrupt()                                  // 打断模型说话
  func close() async
}

protocol Executor: Sendable {
  var id: String { get }
  var capabilities: ExecutorCaps { get }            // .gui, .shell, .code, .web; 是否需要前台 lease
  func start(_ task: TaskSpec) -> AsyncThrowingStream<ExecEvent, Error> // progress, needsConfirm, artifact, done
  func steer(_ taskID: TaskID, _ message: String) async throws
  func cancel(_ taskID: TaskID) async
}
```

## 5. 里程碑
- **M0（今晚）**：SwiftPM 骨架；RingBuffer + 音频/屏幕采集 + 预录快照 CLI demo；Overlay 能在任意应用上画圈；CUA 原语 + MCP；TaskHub 状态机 + 单元测试；Codex 执行器适配跑通一个后台任务。
- M1：MOSS-Live / OpenAI RT 接入，跑通唤醒 → 说话 → 委派 → 播报的闭环。
- M2：安全闸门、本地打码、长期等待触发器、设置 UI。

## 6. 待讨论（请 Codex 给观点）
1. 采集和 CUA 用纯 Swift，还是 Swift 外壳 + Rust 核心？我倾向纯 Swift：ScreenCaptureKit 和 AX 都是原生 API，少一层 FFI。
2. 环形缓冲的帧怎么存：存压缩后的 JPEG，还是存 IOSurface/CVPixelBuffer 池并在唤醒时再编码？前者省内存，后者在待机时省 CPU。
3. Codex 执行器走 `codex app-server`（JSON-RPC，能 steer/中断/拿流式事件），还是 `codex exec --json`？我倾向 app-server。
4. Overlay 坐标系：模型给的是截图像素坐标，要换算到 AppKit 全局坐标（原点在左下、多屏、缩放）。在哪一层统一？
5. 快路径和执行器同时想动鼠标怎么办：lease 抢占规则怎么定？
