# Updraft 夜间进展（2026-12-20 00:44 → 早上）

> 一句话：骨架、底层四大模块、交互总控、两种执行器、MOSS-Live 适配、CUA 的 MCP 服务都已完成，共 70+ 个单元测试全绿。
> 还没跑通的是**需要系统权限的真机部分**，等你授权。

## 你早上需要做的（约 2 分钟）
1. **系统设置 → 隐私与安全性 → 辅助功能**：允许 Claude，或你用来跑命令的终端。没有这个，CUA 基准跑不起来。
2. **屏幕与系统录音**、**麦克风**：同样允许它。这是预录 demo 要用的。
3. 然后可以试跑这几个命令（在 `~/Documents/updraft` 下）：
   - `swift run updraft-demo overlay`：叠加层演示，不需要权限，大约 8 秒。
   - `swift run updraft-demo cua-bench`：CUA 速度基准，操作 TextEdit，不会保存文件。
   - `swift run updraft-demo preroll`：录 15 秒，把最后 10 秒导出到 `/tmp/updraft-preroll/`。
   - `swift run updraft-demo exec-smoke codex`：通过 Codex 执行器跑一个小任务，昨晚已实测 5 秒通过。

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

## 额度
- Codex 周额度昨晚从 68% 涨到 77% 以上（管弦乐对话也在同时消耗）。脚本里加了保险：**周额度 ≥ 85% 时不再派活**。可以用环境变量 `CODEX_WEEKLY_MAX` 调整。

## 下一步（M1）
- 有权限后跑 CUA 基准，按真实数据优化。首先要解决 `act` 每次轮询都重读整棵树的问题。
- 把所有模块装配进 `Updraft.app`（菜单栏应用）。还需要做：快捷键唤醒、本地"是不是在跟我说话"检测、音频播放。
- 接入 OpenAI Realtime 适配器，以及 Codex `thread/realtime` 适配器。
