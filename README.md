# Updraft 🪂

开源的 macOS 实时屏幕助手：**边说边看边操作**。和 OpenAI Skydive 是同一类产品，但做了三处不同：

- **待机唤醒 + 预录缓冲**：待机时只在本机内存里保留最近几秒的声音和画面，不上传。唤醒时把这几秒补进上下文，所以"刚才那个弹窗"这种话它也接得上。
- **交互和执行解耦**：前台的实时语音层只负责听、说、指，长任务交给后台执行器（Codex / Claude Code，用你自己的订阅），做完再回来汇报。
- **自研 CUA 引擎，AX 优先**：用辅助功能树直接操作，能在后台进行、不抢前台。动作批量提交并在本地校验结果，模型看到的是精简文本，不是整屏截图。

## 快速开始

需要 macOS 15+、Swift 6。默认用 **ChatGPT 订阅**（本机已安装并登录 ChatGPT 桌面版即可），不需要任何 API Key。

```bash
tools/make-app.sh --permissions   # 构建 build/Updraft.app，并依次申请所需权限
open build/Updraft.app            # 菜单栏出现 🪂
```

- 唤醒：按 ⌃⌥Space，或者说「updraft / 小伞」。约 20 秒没人说话会自动回到待机。
- 切换模型：菜单 → 实时模型。可选：
  - ChatGPT 订阅（本机识别 + 本机朗读，默认）；
  - 任意 OpenAI 兼容 API（DeepSeek、OpenRouter、本地 Ollama 等）；
  - MOSS-Live（全双工）；
  - OpenAI Realtime。
- 权限：麦克风、语音识别、屏幕录制、辅助功能。可以在菜单 →「权限…」查看。

## 能做什么

| 说法 | 发生什么 |
|---|---|
| 「这个按钮是干嘛的」 | 自动截取鼠标附近，回答并在屏幕上指出来 |
| 「看一下 Safari」 | 按窗口截图：应用在后台或台前调度里也能截完整，不会把它调到前台 |
| 「帮我在 TextEdit 里写……然后加粗」 | 用 CUA 快速操作（批量动作加本地校验） |
| 「交给后台去做……做完告诉我」 | 派给 Codex 或 Claude Code，做完主动开口汇报 |
| 「盯着这个进度条，好了叫我」 | 本地哨兵盯着画面变化，不花 token |
| 「帮我记住……」 | 本地笔记，权限 0600 |
| 对旁边的人说话 | 它判断不是对自己说的，保持沉默 |

## 安全

- 发送、删除、付款这类有后果的操作，只能由**你在本地弹窗里点「允许」**才会执行，模型只能拒绝。
- 密码管理器等敏感应用，引擎既不读取，也不操作。
- 屏幕锁定时拒绝一切界面操作。你一碰鼠标或键盘，控制权立刻交还给你。双击 Esc 急停。

## 给开发者

```bash
tools/build.sh test                                            # 单元测试
open -W -n -g build/Updraft.app --args --selftest              # 静音自检：用合成语音走完整链路 → ~/Library/Logs/Updraft/selftest.log
open -W -n -g build/Updraft.app --args --exec updraft-demo cascade-smoke   # 语音链路测速
open -n -g build/Updraft.app --args --serve-cua 3600           # 把 CUA 以 MCP 形式提供给外部 agent（Unix socket，仅限本用户）
```

- 模块：
  - `CUA`：引擎；
  - `Capture`：音视频采集、预录、按需截图；
  - `Realtime`：各实时模型适配，以及级联语音；
  - `Interaction`：总控；
  - `Executors`：Codex 和 Claude Code；
  - `Overlay`：标注、HUD；
  - `UpdraftCore`：任务中心、策略、安全闸门。
- 设计：`docs/DESIGN.md`。进展：`docs/PROGRESS.md`。
