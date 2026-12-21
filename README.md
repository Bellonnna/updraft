<p align="center"><img src="docs/images/icon.png" width="128" alt="Updraft"></p>

<h1 align="center">Updraft</h1>

<p align="center">开源的 macOS 实时屏幕助手：边说、边看、边动手。<br>
An open-source, voice-first screen agent for macOS. It listens, looks at your screen, and acts in the background.</p>

---

和 OpenAI Skydive 是同一类产品，但走了几条不同的路：

- **待机唤醒 + 预录缓冲**：待机时只在本机内存里保留最近几秒的声音和画面，不落盘、不上传。唤醒时把这几秒补进上下文，所以"刚才那个弹窗"这种话它也接得上。
- **交互和执行解耦**：前台的实时语音层只负责听、说、指。长任务交给后台执行器（Codex / Claude Code，用你自己的订阅），做完再主动开口汇报。
- **自研 CUA 引擎，AX 优先**：直接操作辅助功能树，在后台进行，不抢你的鼠标和焦点。动作批量提交，在本地校验结果。模型看到的是精简的元素大纲，不是整屏截图。同一个任务实测 9–20 秒，Codex 自带的 computer-use 最快是 22.8 秒。
- **任何模型、你自己的订阅**：默认用 ChatGPT 订阅，不需要 API Key。也支持任意 OpenAI 兼容 API、MOSS-Live 全双工和 OpenAI Realtime。

## 快速开始

默认使用 **ChatGPT 订阅**：本机装好并登录 ChatGPT 桌面版即可。

### 从源码安装

需要 macOS 15+，以及包含 Swift 6 的 Xcode 或 Command Line Tools（`xcode-select --install`）。

```bash
git clone https://github.com/Bellonnna/updraft.git
cd updraft
zsh tools/install.sh   # 编译、本机签名、安装并启动（首次启动有授权与选模型引导）
```

不需要 Apple Developer ID：本机编译的应用没有下载隔离标记，安装脚本会自动创建仅存本机的签名身份，系统权限在更新后不会重置。以后升级只需 `git pull && zsh tools/install.sh`。

- **唤醒**：按 ⌃⌥Space，或者说「updraft」「小伞」。说话时可以随时打断它；约 20 秒没人说话会自动回到待机。
- **急停**：连按两次 Esc。
- **设置**：菜单栏图标 → 设置…（⌘,），可以改模型、朗读声音、回声消除，查看权限。

## 能做什么

| 你说 | 它做 |
|---|---|
| 「这个按钮是干嘛的」 | 截取鼠标附近的画面，回答并在屏幕上指出来 |
| 「看一下 Safari」 | 按窗口截图：应用在后台也不会被调到前台（收在台前调度侧栏里的窗口只能拿到缩略图） |
| 「帮我在 TextEdit 里写……然后加粗」 | 用 CUA 快速操作，屏幕上有虚拟光标跟着动 |
| 「交给后台去做……做完告诉我」 | 派给 Codex 或 Claude Code，做完把结果放好，用一句话告诉你 |
| 「盯着这个进度条，好了叫我」 | 本地哨兵盯着画面变化，不花 token |
| 「帮我记住……」 | 写进本地笔记（权限 0600） |
| 你在跟旁边的人说话 | 判断不是对它说的，保持沉默 |

## 你去忙别的时

大多数时候你和它一起干活，它直接在前台做、你看得见。只有你把任务交出去、自己去做别的事，它才在后台做，做完再交给你。它会根据你此刻在做什么决定怎么做、怎么说：

| 你在 | 它怎么干活 | 结果怎么到你手上 |
|---|---|---|
| 和它说话，或交代完还在原来的窗口里 | 前台操作你都看得见，你一动鼠标它就让开 | 直接说 |
| 切到别的应用或全屏干活 | 只做不占屏幕的部分；需要前台或鼠标的步骤等你停下再做 | 角落一张卡片，一句话；点一下就听完整结果 |
| 离开（5 分钟没碰电脑，看视频、演示不算） | 需要前台的步骤也可以做，做完把你的窗口和鼠标放回原处 | 先攒着，你回来时给一张卡片 |
| 锁屏 | 只做不需要屏幕的部分 | 同上 |
| 开会或通话 | 不出声，不动屏幕 | 静音卡片 |

交付的是结果，不是报告：它自己检查过才说做好了，文件就地保存、网页停在结果页、消息只写进输入框等你发。只有需要你拍板、做不成、或者和你要的不一样时才会打扰你。没有任务在跑时，实时连接两分钟后自动断开；有任务在跑时，电脑不会自动睡眠。

## 安全

- 发送、删除、付款这类有后果的操作，必须由**你在本地确认卡片上点「允许」**才会执行，模型只能拒绝。确认卡片不接受 AX 动作和程序合成的点击。
- 密码管理器等敏感应用，引擎既不读取也不操作。
- 屏幕锁定时拒绝一切界面操作。你一碰鼠标或键盘，控制权立刻交还给你。

## 架构

```
 麦克风 / 屏幕 ──► Capture（预录环形缓冲、按需截图）
                       │
 唤醒词 / 热键 ──► Interaction（总控、上下文账本、策略） ◄──► Realtime（级联语音 / 全双工模型）
                       │                    │
                       ▼                    ▼
                 CUA（AX 引擎）       Executors（Codex / Claude Code，后台长任务）
                       │
                 Overlay（HUD、虚拟光标、确认卡片）
```

| 模块 | 职责 |
|---|---|
| `CUA` | AX 优先的界面操作引擎；也可以用 MCP 提供给外部 agent（`--serve-cua`） |
| `Capture` | 音视频采集、预录、按窗口截图、回声消除 |
| `Realtime` | 实时模型适配；本机识别 + 模型 + 本机朗读的级联语音 |
| `Interaction` | 待机/唤醒状态机、工具路由、通知策略 |
| `Executors` | Codex app-server 和 Claude Code 执行器 |
| `Overlay`、`DesignSystem` | 浮层界面和设计令牌 |
| `UpdraftCore` | 任务中心、输入租约、安全闸门 |

文档：[设计](docs/DESIGN.md) · [设计规范](docs/DESIGN-SYSTEM.md) · [进展](docs/PROGRESS.md)

## 开发

```bash
tools/build.sh test                                                  # 单元测试
open -W -n -g build/Updraft.app --args --selftest                    # 静音自检：用合成语音走完整链路
open -W -n -g build/Updraft.app --args --render-ui /tmp/updraft-ui   # 离屏渲染所有窗口（浅色、深色）
open -W -n -g build/Updraft.app --args --echo-test                   # 外放回声测试
open -n -g build/Updraft.app --args --serve-cua 3600                 # 把 CUA 以 MCP 提供给外部 agent（Unix socket，仅限本用户）
```

## 许可

[MIT](LICENSE)。Updraft 是独立项目，与 OpenAI 无关；Skydive、ChatGPT、Codex 是 OpenAI 的商标。
