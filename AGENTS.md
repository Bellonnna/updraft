# Updraft 协作约定（Codex / Claude 共用）

项目：开源的 macOS 实时屏幕 Agent（实时音视频 + CUA + 全局 Overlay + 待机/预录缓冲）。设计见 `docs/DESIGN.md`。

## 分工
- **Claude**：架构、接口定义、TaskHub/Realtime/Executors 上层模块、集成、评审。负责所有外部调研。
- **Codex**：底层模块（RingBuffer、Capture、CUA、Overlay）的实现和单元测试。

## 给 Codex 的规则（额度有限，请务必遵守）
1. **不要做联网调研，不要大范围浏览仓库。** 需要的背景都在 `docs/DESIGN.md` 和任务说明里。缺信息就在回复里提问，不要自己去查。
2. 讨论类问题：直接给观点和理由，**中文，≤ 400 字**，不要复述题目。
3. 写代码类任务：完成后回复 ≤ 200 字，说明改了哪些文件、怎么验证、有哪些已知问题。不要贴大段代码。
4. 只改任务指定的目录，不碰其他模块的文件。

## 工程约定
- Swift 6.x，SwiftPM，macOS 14+ API（本机 macOS 27，Xcode 27.3）。开启 strict concurrency。
- 模块放在 `Sources/<Module>/`，测试放在 `Tests/<Module>Tests/`。用 `swift build` 和 `swift test` 验证。
- 需要系统权限（录屏、辅助功能、麦克风）的代码要可注入/可 mock，单元测试不能依赖真实权限。
- 不引入第三方依赖，除非任务里明确允许。
- 不 commit；由 Claude 评审后统一提交。
