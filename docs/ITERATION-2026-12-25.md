# 对照 Skydive 的迭代设计（2026-12-25 夜）

## Skydive 是怎么演示的

没有找到官方视频的文字稿。下面的内容来自 OpenAI 官方页面、帮助文档，以及 MacStories、The Verge、VentureBeat 等媒体对演示过程的转述（来源附在文末）。

**演示了什么**
- 玩 2048：一句"上""下"，方块几乎同时动。
- Gmail 写信：用户还没说完，它已经点开了写邮件。用户边说，它边在一秒内改写正文。
- 用 Photo Booth 玩石头剪刀布：比分叠加在屏幕上。
- QuickTime 找镜头：在一小时的视频里快速拖动进度条，找"戴墨镜的人"。
- 快捷指令：远程口述需求，它自己搜到 RSS 地址、配好动作，最后停在系统的权限弹窗前。
- Illustrator 画钟、Photoshop 修图：说一句"还是原来的曝光好"就退回去。
- 教学模式："教我怎么做"，它就在屏幕上圈出要点的按钮。

**交互方式**
- 全局快捷键唤醒。
- 屏幕顶部居中有一条状态条，可以拖到角落，显示"正在听"或当前在做的动作。
- 默认不出声，只在屏幕上显示文字气泡、圈选和批注；社区有人提需求要语音回复。
- 语音和打字用 ⌘D 互切。
- 指针速度分三档。
- 用户动鼠标或开始打字，它就让出控制。
- 停止：Stop 按钮、1 秒内按两次 Esc、再按一次快捷键。
- 发消息或永久删除之前会停几秒给你看，遇到系统权限弹窗会停下。
- 有自定义指令和记忆，记忆可以重置。

**批评**
- 额度消耗很快：只开着听也计费，15 分钟就用掉周额度的 6%。
- 太快反而来不及喊停。
- 公共场合没法用语音。
- 没有 API。
- 有人希望有撤销记录、限定操作范围和试运行。
- 整个屏幕都推给厂商，没有遮蔽区域，有人拿它和 Recall 比。
- 只能在前台跑：它接管整台 Mac，锁屏后不能用。

## Updraft 现在的位置

| Skydive 有的 | Updraft | 说明 |
|---|---|---|
| 快捷键唤醒、顶部状态条、显示当前动作 | ✅ | ⌃⌥Space；悬浮条可以拖，显示"打开 xx""操作 Chrome" |
| 默认只出字不出声 | ✅（**超越**） | 三种回答方式。打字提问默认只显示文字，也可以选"说话＋文字" |
| 语音和打字互切 | ✅ | ⌃⌥↩ 打字，⌃⌥Space 切回语音；打字时麦克风**不上传** |
| 屏幕批注 | ✅ | 箭头、框、圈、文字板；文字板有关闭和拷贝按钮 |
| 自己的光标 | ✅ | 代理光标；多数操作走后台 AX，不抢用户的鼠标 |
| 用户动手就让出控制 | ✅ | 真实输入会撤销租约，1.5 秒内不再抢 |
| 双击 Esc、Stop 停止 | ✅ | 同时取消后台任务和哨兵 |
| 发送或删除前暂停 | ✅（**超越**，今晚做的） | Skydive 是停几秒；Updraft 弹本地确认卡，**必须亲手点**，模型不能替你确认 |
| 记忆 | ✅ | remember / recall_history |
| 叫别的 AI 干活 | ✅（**超越**） | 多步任务交给 Codex 或 Claude Code 在后台跑，做完主动汇报 |
| 话没说完就开始做 | ❌ | Gemini Live 要等一轮说完。这是端到端模型的长处，短期追不上 |
| 后台运行 | ✅（**超越**） | 后台窗口也能截图、操作，不用把应用叫到前台 |
| 有 API | ✅（**超越**） | 自带 MCP 服务器 `updraft-cua-mcp` |
| 待机不计费 | ✅（**超越**） | 待机时只在本机预录和识别唤醒词，唤醒后才连模型 |

## 今晚做的（按顺序）

1. **打包后不再要登录密码**：密钥改由系统的 `/usr/bin/security` 读取，这个程序不会随打包改变。
2. **额度可见**：菜单显示"今天 n/20 次"，快用完时提醒，被限流时用中文说明多久后恢复。
3. **选中即问**：选中一段文字再按 ⌃⌥↩，输入框自动附上这段文字（可以去掉）。不经过剪贴板，密码类应用和密码框不读。对应 Skydive 被批评的"公共场合没法用"。
4. **最近的对话**：字幕会消失，菜单里可以把最近几轮重新调出来。
5. **敏感操作由用户确认**：Live 可以自己点"发送""删除""付款"了，但会先弹确认卡，你点了才执行。原来这类操作一律交给后台，要 40–80 秒。
6. **不让 Updraft 看的应用**：在「设置 → 隐私与记忆」里列出，Updraft 既不截它，也不操作它。对应 Skydive 没有遮蔽区域的批评。
7. **自定义指令和清空记忆**：对应 Skydive 的 Custom instructions 和 Reset memory。
8. **操作记录**：Live 打开过什么、点过什么，在菜单"最近的操作"里一目了然。对应"撤销日志"的需求，先做到可见。

## 没做、留给之后的

- 话没说完就开始做：需要模型侧支持。
- 指针速度三档：现在多数操作走后台，没有可见的指针移动，意义不大；以后做画布类操作时再加。
- 撤销：先有操作记录，再看哪些动作能安全回退。
- 口头改批注颜色：价值不大。

## 来源

- https://openai.com/index/meet-skydive/
- https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows
- https://learn.chatgpt.com/docs/features/skydive
- https://www.macstories.net/stories/openais-skydive-redefines-computer-use-again/
- https://venturebeat.com/orchestration/openai-unveils-skydive-a-persistent-audio-visual-agent-that-controls-your-entire-computer-by-voice-in-near-realtime
- https://techcrunch.com/2026/12/14/openais-skydive-offers-high-speed-voice-controlled-computer-use/
- https://www.pcworld.com/article/3313128/chatgpts-new-skydive-voice-controls-chew-through-a-weeks-usage-in-hours.html
- https://daily.dev/posts/openai-s-skydive-a-fast-computer-use-agent-tested-early-luzhy90tg
- https://9to5mac.com/2026/12/14/openai-launches-skydive-a-new-way-to-control-your-mac-by-voice-with-chatgpt/
- https://newatlas.com/ai-humanoids/openai-skydive-computer-control/
- https://mjtsai.com/blog/2026/12/18/skydive/
- https://daringfireball.net/2026/12/skydemo
