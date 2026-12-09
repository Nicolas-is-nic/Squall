# 实施计划：Mac 端终端输出有序投递

基线 `bdaae47`。分两阶段，阶段一结束有用户复现的判定闸门，证伪则回滚并回到规划。

## 阶段一：诊断插桩（临时，不提交；主会话直接改）

- [x] 确认工作区干净：`git status --porcelain`
- [x] 改 `app/Sources/Squall/Session/TerminalSession.swift`：
  - `Relay` 加 `dataSeq`、`eventSeq`，`onData`、`onEvent` 带序号
  - `relayData`、`relayEvent` 队列块内序号自增后转发
  - `start()` 打启动标识行，投递方式保持逐块 `Task`
  - `deliver` 带序号重载：乱序检测、最近 8 块预览环、限频 NSLog
- [x] 校验：`cd app && swift build`
- [x] 装诊断包：`./scripts/build-app.sh`
- [x] 闸门：用户按方案 4.2 复现取证，按 4.3 判定：证实
- [x] 结论与日志证据回填方案第 11 章

回滚点：`git checkout -- app/Sources/Squall/Session/TerminalSession.swift`

证伪时：回滚，任务退回规划（更新 `prd.md` 与方案，重新定方向），不进入阶段二。

## 阶段二：修复（证实后；派发 `trellis-implement`，再派发 `trellis-check`）

- [x] 撤掉阶段一插桩：还原 `TerminalSession.swift`
- [x] 实施任务链串行化（方案 5.1）：`Relay` 加 `dataTail`、`eventTail`，`start()` 改为链式投递；`deliver` 不动
- [x] 新增回归测试（方案 5.5）：`TerminalSessionE2ETests` 里顺序递增断言
- [x] 校验：`cd app && swift build`；`cd app && swift test`
- [x] 版本号 1.3.2 三处：`scripts/build-app.sh:54`、`app/Sources/Squall/Core/L10n.swift:131`、`:472`
- [x] 根 `AGENTS.md`「当前版本」段：两端均为 v1.3.2，分别注明修复内容
- [x] 装包：`./scripts/build-app.sh`（1.3.2 正式包已装，诊断残留零命中）；用户按方案第 8 章走查待补
- [x] 规范回写：`.trellis/spec/macos/c-abi-bridge.md` 新增「Relay 到 actor 的投递必须串行化」
- [x] 方案第 11 章回填；提交计划已确认并执行（`6f4d2e0`、`ce7e51e`）；用户 2026-12-09 真机验收通过

回滚点：还原 `TerminalSession.swift`、`SquallTests.swift` 与版本号三处。

## 完成前检查（来自 `.trellis/spec/macos/index.md`）

- [x] `swift build`、`swift test` 通过
- [x] 验收用 `/Applications/Squall.app`，不用 `swift run`
- [x] 调试用的 `NSLog` 已全部删除
- [x] 无新增文案键（本轮不涉及 L10n，页脚版本号除外）
