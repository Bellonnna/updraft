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

## 0.5 对 Skydive 的修正理解与我们的定位（00:58 补充）

**Skydive 实际怎么做的**（VentureBeat/OpenAI 帮助中心）：
- **只有一个模型（GPT-6.1 Terra）**：连续看整个桌面的视频、听原始音频 token，边听边推理边点击。没有"语音模型 → CUA agent"的交接，这正是它比旧的截图循环快 17–26 倍的原因。
- **一直在听，没有唤醒词，没有按键说话**：由模型自己判断你是不是在对它说话。听着也计费，Pro 用户每周大约 5–25 小时。
- **第四个组件是安全探针**：每个动作 token 执行前，都先过小模型探针，风险高的再交给推理模型复核。遇到发送、删除等动作会暂停等确认。
- 用的是**用户的真实光标**，用户一动鼠标就交回控制权。Overlay 只是按需画的标注，不是常驻图层。
- 不支持本地打码敏感窗口，原始音视频在云端处理。

**Clicky / HeyClicky**（farzaa/clicky，MIT 开源，YC 2026 春季批，四月发布）：用户的想法它早有一部分。
- 按住 ⌃⌥ 才说话、才截屏。整条链路是 AssemblyAI 转写 → Claude（截图 + 文本）→ ElevenLabs 朗读。
- Claude 在回复里写 `[POINT:x,y:label:screenN]` 标签，让一个"小三角"飞到目标位置。
- "Clicky agent" 会派后台 agent 干活。开源版只是早期代码，已停更。
- 弱点：坐标纯靠模型猜（没有用 AX 校准）、三家云服务串行导致延迟高、截图全量上传。

**所以 Updraft 不追求复刻 Skydive 的端到端模型**（开放生态里没有这样的模型），走另一条路：
1. **全双工前端 + 快反射 + 后台执行器**（这个思路 arXiv:2609.19334 也验证过），兼容任何实时模型和任何 agent CLI。
2. **待机 + 本地预录缓冲**：Skydive 是一直在线、按时间计费的，Clicky 是按键才看、会错过上下文。我们待机时只在本地缓冲，唤醒时把之前几秒补上。
3. **待机时用"是不是在跟我说话"检测**作为唤醒方式之一，不只靠唤醒词：本地 VAD → 本地短句 ASR → 轻量判断是不是在对助手说话。这样接近 Skydive"自己判断"的体验，但不用一直上传。
4. **指向用 AX 吸附**：模型给出大致坐标或描述，再吸附到最近的辅助功能元素的边框上。这一点 Clicky 没做。
5. **安全分两层**：先过代码规则闸门（已实现），可选再加一个小模型复核，对应 Skydive 的探针。另外支持**本地敏感窗口打码**，这点 Skydive 没有。
6. 实时层多一个候选：**Codex app-server 的实验接口 `thread/realtime/*`**。它自带"语音 → 交给 Codex 执行"的机制，走用户的 ChatGPT 订阅，留到 M1 探索。

## 0.6 修正与新输入（12-20 上午）

**修正**
- 社区里的开源复刻大多也是"AX 优先、截图兜底"（openskydive、open-dive、spacedive、Rust 版 open-skydive、Tandem 等），这不是我们独有的思路。我们真正的差异点是：批量动作并在本地校验后置条件、待机 + 预录缓冲、交互与执行解耦并复用用户订阅、事件触发的等待任务。
- Codex 自带的 CUA **可以从外部调用**：由签名过的 `codex app-server` 启动后，用 `mcpServer/tool/call` 调工具，不跑模型回合，也不耗 token。12-20 实测 `list_apps` 冷启动 1.3s、热调用 9ms。`get_app_state` 需要逐个应用经 elicitation 获得用户批准。它的元素编号在每次点击后会重排，所以不能批量操作。计划把它作为 CUA 的第二个后端。
- 对 CUA 上下文的表述更正：CUA 引擎的**原始数据**（完整 AX 树、原始截图）不直接进模型；模型通过 `quick_state`/`quick_act` 或 MCP 的 `get_app_state`/`act` 调用 CUA，拿到的是压缩后的带编号元素大纲，以及动作报告/diff。

**Skydive 逆向拆解给我们的启示**（来源：用户提供的第三方静态逆向文章，未经核实）
1. **视频和 AX 是两条并行通道**。AX 先做 9 项精简（把标题关联到对应控件、拍平布局容器、裁掉不可见子树、链接转成 Markdown），之后只发 diff。→ 我们的 `describe` 也要做这几项精简，并且首帧之后只发增量。
2. **对 Electron/Chromium 应用主动开启 AX**（AXEnablementAssertion）。→ 对这类应用设置 `AXManualAccessibility` 或 `AXEnhancedUserInterface`，VS Code、Slack、Chrome 的可操作性会大幅提升。**最高优先级。**
3. **共享控制**：检测到用户的物理输入时，释放所有按住的修饰键和鼠标键，进入一段静止期，并 NACK 掉队列里还没执行的动作；虚拟光标和用户的物理光标分开。另外还有安全输入检测（SecureInput）、防止焦点被抢、自动输入时临时关闭"连按两下空格变句号"、高危点击前的倒计时提示（ClickPacing）。→ 我们要补上：释放修饰键、检测 `IsSecureEventInputEnabled`、关闭句号替换、批量动作在租约被收回时中止剩余步骤。
4. **多屏拼图**：鼠标所在的屏幕用高清大图，其他屏幕压成缩略图条放进同一帧；用帧代际栅栏（DisplayFrameFence）拦截基于旧坐标的过期动作。→ 在 Capture 和 Geometry 里实现。
5. **流式指令**（begin/delta/ready）：指令在生成过程中就开始执行。另外用 SEI 时间戳把端到端延迟拆成 12 段。→ 我们把延迟遥测从"说话结束"一直打到"效果落地"，按段统计。
6. **记忆**：本地 SQLite 存状态（带乐观锁）和待发送队列；VFS 笔记（任务笔记、`memory.md`、`preferences.md`）加密落盘；历史截图和音频由云端按需**分页拉取**。→ 和"上下文账本"一致：笔记 + 历史分页做成模型工具，按需检索，不全塞进上下文。
7. **预热建连**：提前拿到预留票据，唤醒时直接复用。→ 待机时一检测到 VAD 的 speechStart 就并行预连实时模型，用来掩盖建连延迟。
8. **引导式授权**（SkyPermissions）：读取"系统设置"当前页面，在旁边显示带箭头的指引浮窗。→ 我们首次启动的授权体验照此做。
9. Skydive 也通过 `codex app-server` 复用宿主登录，跟我们的执行器是同一种思路。

**Gemini Neon 的点子（原文见 `.collab/gemini-ideas-1.md`）和采纳计划**
- ✅ **场景门控 + 轻判别器（外挂的受话人判断）**：根据是否在通话、前台应用、AX 焦点是否在输入框来动态调整阈值；再用本地 ASR 识别出的开头几个字和语调做打分。这条直接接在唤醒词检测后面，摄像头视线作为可选信号。
- ✅ **灰区微光 + 停手确认**：判别器不确定时，菜单栏只亮一下微光；如果 1 秒内用户停止打字或看向屏幕，就当作确认，把 10 秒缓冲发出去。利用用户的自然动作来确认，免去显式唤醒。
- ✅ **指代词局部裁剪**：听到"这个""上面"时，只截取鼠标附近或 AX 焦点元素所在的区域，不发全屏。图更清楚，token 也少很多。
- ✅ **热参数 + 冷代码双轨共创**：页面暴露一组音频和 3D 参数总线，实时层把说话、哼唱直接转成参数 JSON，经 WebSocket 毫秒级调整；结构性的修改交给执行器异步完成，再热替换。
- ✅ **分域锁 + 最新指令覆盖**：按音频、几何、脚本分域，不同域的指令并行执行；同一个域里来了新指令，就取消旧的、合并新的。
- ❓ **声源方向过滤**（Gemini 第 2 轮提出）：用 Mac 的多麦克风阵列判断声音从哪个方向来、离得多近，只有对着屏幕近距离说话才放行。**待验证**：macOS 一般只提供已经波束成形的单声道，未必拿得到多路原始音频。
- 💡 他认为最被低估的机会：把用户随口交代的事沉淀成可复用的跨应用自动化流程，和我们 M2 计划的"轨迹缓存"合并考虑。

**新需求**
- 前置摄像头：独立采集。本地用 Vision 检测视线，作为"是不是在跟我说话"的信号（不上传）；只在用户要求时才把画面发给模型，或者以画中画形式合进屏幕帧。
- 语音常开、视觉按需：分 L0 到 L4 五级，由本地哨兵和模型布置的哨兵触发升级。
- 语音实时共创（参考 Google 发布的 Gemini Helium 演示 "disco edition"）：说话、哼唱时，代码、声音和画面近实时地跟着更新。需要四样东西：快速模型做执行器、热重载预览、语音指令流水线化地 steer、overlay 展示变化。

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

## 2.5 CUA 速度：头号工程目标

Skydive 成功的决定性因素是 CUA 极快（比旧方案快 17–26 倍）。它靠的是专门后训练的端到端模型，我们做不到。所以**用工程手段把"每一步要调用多少次模型、每次调用要等多久"压到最低**：

1. **优先走辅助功能 API**：能用 AXPress、AXSetValue、AXFocus 直接操作元素就不移动光标，也不需要截图再定位。像素点击只作为兜底，用在画布类应用上。
2. **本地维护实时世界状态，不走截图循环**：用 AXObserver 订阅窗口、焦点、值变化的通知，增量更新一棵精简的 AX 树（只保留可见、可交互、带编号的元素），再加上 ScreenCaptureKit 的最新帧。动作执行后，**立刻返回状态差异**（"弹出了对话框 X，按钮 Y 变成可用"），不重新发一整张截图。
3. **一次规划多步，本地校验**：给模型一个 `act([{action, target, expect}...])` 工具，一次提交多个动作。每一步执行后，由本地检查 `expect` 后置条件（元素出现、值相等、窗口标题变化），用事件驱动的方式等待，不用固定 sleep。**只有偏离预期时才回头问模型。**
4. **边听边准备**：用户还在说话时，就根据部分转写里的名词，预先在 AX 树里搜索候选目标并给它们编号。模型开口时，目标已经准备好了。
5. **轨迹缓存（UI 的 JIT）**：成功的动作序列按"应用 + 意图"存下来（比如"在 Excel 对这一列求和"）。下次先用确定性方式回放，每步做校验，失败再交回模型。越用越快。
6. **能不走 GUI 就不走**：有 AppleScript/JXA、URL Scheme、快捷指令、CLI 可用时，直接调用。复杂任务交给 Codex 或 Claude Code 在 shell 层完成。
7. **模型分级**：落点判断（grounding）和单步动作用小而快的模型，规划用大模型。工具调用的参数一流完就立刻执行，并行抓取下一次观察。
8. **用数字驱动**：内置延迟基准，记录首个动作耗时、每步耗时、每个任务调模型的次数，并做一组本地小任务集。每次优化都要拿数字说话。

**目标**：单步直达操作（"点保存"）从说完到动作 < 700 ms；10 步内的常见任务，模型调用 ≤ 3 次。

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
6. **（最重要）第 2.5 节的 CUA 提速方案**：你觉得哪几条收益最大、哪几条不现实？还有什么我没想到的提速手段？尤其是 AXObserver 增量状态、`act` 批量动作加后置条件校验、轨迹缓存这三条，底层怎么实现最稳？

## 7. 第一轮讨论决议（Claude × Codex，01:05）
完整记录在 `.collab/r1.*`。
- 采集和 CUA 用纯 Swift。待机时存 JPEG 环形缓冲，同时保留"最新一帧原始帧"，供 CUA 随时取用。编码异步执行，积压时丢掉旧帧。
- Codex 执行器优先走 app-server，`codex exec` 作为降级。
- 新增 **Geometry 模块**：内部统一用 Quartz 全局逻辑点。每帧都带 displayID、裁剪区域、缩放比例和布局版本号，Overlay 输出时再转成 AppKit 坐标。
- 抢占优先级：用户 > 快路径 > 执行器。快路径只能在动作边界处抢占；拖拽、组合键这类动作要先完整释放。每一步派发前都重新检查 lease。
- **修正**：AX 写操作（AXPress、AXSetValue）也必须持有 lease，因为它们同样可能抢焦点、弹窗、发送消息。只有读操作不需要 lease。
- **修正**：安全闸门和本地脱敏提前到第一次联网之前，覆盖截图、AX 文本和语义时间线。
- 音频回调里禁止阻塞、分配内存和编码；导出快照不能卡住写入方。
- CUA 提速的优先级：原生接口直达 > `act` 批量执行 > AX 增量状态 > 边听边预搜索 > 轨迹缓存（推迟到 M2，只缓存语义选择器和前后置条件，不缓存坐标和运行时编号）。
- AXObserver 只用来提示缓存失效，不当作唯一可信来源。元素编号绑定状态版本号，操作前检查编号是否仍然有效。
- 延迟要分段计量 p50/p95：用户说完 → 模型给出参数 → 动作派发 → 界面生效。700 ms 先当作待验证的目标。
