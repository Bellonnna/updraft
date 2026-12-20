# Updraft 夜间进展（2026-12-20 00:44 → 09:00）

> 一句话：骨架、底层四大模块、交互总控、两种执行器、MOSS-Live 与 OpenAI Realtime 两个实时适配器、CUA 的 MCP 服务、菜单栏 `Updraft.app` 都已完成。Codex 交叉评审出的 8 个问题已全部修复，105 个单元测试全绿。
> 还没跑通的是**需要系统权限的真机部分**，等你授权。

## 你早上需要做的（约 2 分钟）
1. **系统设置 → 隐私与安全性 → 辅助功能**：允许 Claude，或你用来跑命令的终端。没有这个，CUA 基准跑不起来。
2. **屏幕与系统录音**、**麦克风**：同样允许它。这是预录 demo 要用的。
   **语音识别**：第一次启动 `swift run Updraft` 时会弹出请求，用于本地语音唤醒。不授权也没关系，⌃⌥Space 照常可用。
3. 然后可以试跑这几个命令（在 `~/Documents/updraft` 下）：
   - `swift run updraft-demo overlay`：叠加层演示，不需要权限，大约 8 秒。
   - `swift run updraft-demo cua-bench`：CUA 速度基准，操作 TextEdit，不会保存文件。
   - `swift run updraft-demo preroll`：录 15 秒，把最后 10 秒导出到 `/tmp/updraft-preroll/`。
   - `swift run updraft-demo exec-smoke codex`：通过 Codex 执行器跑一个小任务，昨晚已实测 5 秒通过。
   - `swift run Updraft`：启动菜单栏应用（🪂）。用 ⌃⌥Space 唤醒。在菜单里选实时模型（MOSS-Live 或 OpenAI Realtime），再填对应的 key，会存进钥匙串；也可以设环境变量 `MOSS_API_KEY` 或 `OPENAI_API_KEY`。如果只想调试界面、不想开麦克风和录屏，加环境变量 `UPDRAFT_NO_CAPTURE=1`。

## 分工与过程
- 设计稿：`docs/DESIGN.md`。第 0.5 节是修正后的 Skydive 理解和对 Clicky 的研究，第 2.5 节是 CUA 提速方案，第 7 节是和 Codex 讨论后的决议。
- 和 Codex（gpt-6.3-astra）的全部对话在 `.collab/r*.prompt.md`（我发的）和 `r*.out.md`（它的回复）。共 4 轮：1 轮讨论，3 轮写代码。
- **Claude 写的**：UpdraftCore（TaskHub、输入控制权、播报策略、安全闸门）、Executors（Codex app-server、Claude Code）、Realtime（MOSS-Live）、Interaction（总控）、updraft-cua-mcp。
- **Codex 写的**：Geometry、CUA 引擎（AX 优先、`act` 批量动作加后置条件校验、过期编号检测）、RingBuffer（无锁 PCM 环）、Capture（音视频采集、关键帧、H.264、时间线、预录总入口）、Overlay（多屏叠加层、伙伴光标、HUD、双 Esc 急停）。

## 重要发现
1. **Skydive 是单一端到端模型**（GPT-6.1 Terra），边看边听边操作。不是"语音模型 + 单独的 CUA"，所以你的公式需要修正。另外它还有一层每个动作都要过的安全探针。
2. **Clicky / HeyClicky**（YC 2026 春季批）早就做了按住快捷键说话、光标指引、派后台 agent。开源版已停更，弱点是坐标全靠模型猜、延迟高。
3. **Codex 自带的 CUA 引擎**只在 Codex 桌面应用内部能初始化，外部调用会报"未认证"或"启动超时"。所以 GUI 操作用我们自己的 CUA，并包成了 MCP。
4. **Codex app-server 有实验性的 `thread/realtime/*` 接口**：实时语音，并且能把任务交给 Codex 执行，走 ChatGPT 订阅。这可以作为实时层的一个候选，值得在 M1 探索。
5. MOSS-Live 1.1 的完整协议已对接（自带待机唤醒；**12-21 15:00 前免费**，值得趁这段时间测试）。

## Codex 交叉评审（第 5 轮）修掉的 8 个问题
- 模型可以自己调用 `confirm_task` 批准高风险操作。现在模型只能拒绝，批准必须由用户在系统弹窗里点。
- 待机状态下，模型的工具调用仍会被执行。现在一律忽略。
- 读取界面时可以绕过应用黑名单，比如读 1Password。现在读取前后都会检查。
- 输入控制权在动作执行完之前就释放了。现在整个 `act` 过程都持有。
- MCP 弹出确认之后没有再次检查用户是否空闲。现在会重新检查。
- 在启动阶段取消任务仍会继续发 `turn/start`。现在已修复。
- 待处理的确认会被后来的覆盖。现在改成队列，按先后处理。
- JSON-RPC 请求没有超时。现在加了 30 秒超时。

## 两个踩过的坑（记一下）
- **"编译卡死 54 分钟"其实是 Mac 睡着了。** caffeinate 到期了，CPU 时间只有 35 秒。现在 caffeinate 会一直开到大约 09:30。
- **Swift 的 async main 里不能手动转 NSApp 事件循环。** 一旦 CFRunLoop 返回，进程就会直接 `exit(0)`。必须用 `NSApplication.run()`，把异步工作放进 `Task` 里。

## 额度
- Codex 周额度昨晚从 68% 涨到 77% 以上（管弦乐对话也在同时消耗）。脚本里加了保险：**周额度 ≥ 85% 时不再派活**。可以用环境变量 `CODEX_WEEKLY_MAX` 调整。

## 下一步（M1）
- CUA 的“重读整棵树”问题第 6 轮已经解决（Codex 写的）。动作执行后先用廉价探针确认效果，只读焦点元素、提示元素，或者在焦点窗口内最多搜 150 个节点；探针判断不了才整棵重读。下一步也能安全复用编号。`cua-bench` 默认跑 20 轮，输出每步 dispatch 和 verify 的 p50、p95，**有权限后跑一下，就能看到真实延迟**。Codex 判断剩下最大的开销是首次整棵读取和跨进程通信。
- **长期等待任务 + 事件触发**（你架构图右下角那块。Codex 第 9 轮写了 TaskHub 调度和 macOS 事件监听，我加了交互层工具 `schedule_task` 并接进 App）：
  - 支持的触发条件：几分钟后、某个时间点、文件出现、文件被修改、某个 App 启动或退出、另一个任务结束（可以串成任务链）。
  - 等待期间不占用模型，也不占用执行器。条件满足后，自动把"触发：…"附加到上下文里再交给执行器。
  - 支持超时（默认 24 小时）和取消。等待中的任务保存在 `~/Library/Application Support/Updraft/waiting-tasks.json`（权限 0600），重启后会恢复；已经过点的定时任务重启后立即执行。
  - 不需要任何系统权限。
- **本地语音唤醒**（Codex 第 8 轮写检测器，我接进 App）：待机时只在本机识别唤醒词，默认是 "updraft"、"嘿 updraft"、"小伞"、"伞兵"。强制在本机识别，不允许回退到云端，识别文字只放内存。只在有人说话的时候才识别，每段话最多 6 秒，开头多带说话前 300ms 的音频，命中后有 3 秒冷却。唤醒时，你刚才说的那句话会作为上下文带给模型。如果没有语音识别权限，只关掉语音唤醒、弹一条提示，本地缓冲照常运行。App 已经内嵌 Info.plist，带麦克风、语音识别、屏幕录制三项权限说明，第一次启动会请求语音识别权限。**还没在真机上测过。**
- `Updraft.app` 已经装配好，包括快捷键唤醒、语音唤醒、音频播放和确认弹窗。还需要做：比唤醒词更自然的"是不是在跟我说话"检测（比如结合视线、前台应用），（菜单里已可切换实时模型：MOSS-Live 或 OpenAI Realtime；两者的 key 都存在钥匙串里。）
- OpenAI Realtime 适配器已写好，带单测（16k→24k 重采样、打断、工具调用去重），但**字段名还没在真实 API 上验证**。Codex `thread/realtime` 适配器已经写好（Codex 第 7 轮），也跑了真机冒烟测试 `updraft-demo rt-smoke`，结果是**ChatGPT 订阅登录不能用**：服务端返回 "realtime conversation requires API key auth"（必须用 API key 登录）。所以"实时语音走 Plus 订阅"这条路目前不通，用订阅的部分只能放在执行层，也就是 Codex app-server 执行器，已经验证可用。实时层目前的选择是：MOSS-Live（12-21 前免费），或者 OpenAI Realtime（API key）。
- Codex 提到一个对我们有用的字段 `clientManagedHandoffs`：打开后，后台结果什么时候播报由我们的 TaskHub 决定，不会自动打断用户。
