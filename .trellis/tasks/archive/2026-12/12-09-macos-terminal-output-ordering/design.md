# 设计：Mac 端终端输出有序投递

完整证据链、备选方案与决策见 `agent_docs/archive/1.3.2-Mac端-终端输出有序投递改造方案.md`，本文只记技术设计的要点。

## 边界

- 只动 `app/Sources/Squall/Session/TerminalSession.swift`、`app/Tests/SquallTests/SquallTests.swift`、Mac 版本号三处、根 `AGENTS.md` 版本说明
- 不动 Rust 核心、事件信封、SwiftTerm、Windows 端、输入方向、`deliver` 的路由与缓冲逻辑

## 现状与问题

- `relayData`（`TerminalSession.swift:266-273`）在 Rust 线程上拷贝每块并 `relay.queue.async` 转发，串行队列保证到 `onData` 为止有序
- `start()`（`:138-149`）里每个块各起 `Task { await session.deliver(...) }`。这些 Task 不挂 actor、由全局线程池执行后再跳到会话 actor，次序无保证
- 表现：粘贴回车后产生的紧邻输出块（回显、换行、提示符）偶发错位。根因尚未实证

## 阶段一：诊断（临时代码，不提交）

- `Relay` 加 `dataSeq`、`eventSeq`，只在 `queue` 上读写；`onData`、`onEvent` 带序号
- `start()` 投递方式不变，只加启动标识行 NSLog
- `deliver` 带序号重载：`seq <= maxSeq` 即乱序，NSLog 到达序、已投递到的序、延迟块与最近 8 块的预览（前 64 字节，控制字符转义）；前 50 次每次打，之后每 100 次打一条
- 约束：回调入口仍只拷贝并经 `Relay.queue` 转发（`.trellis/spec/macos/c-abi-bridge.md`）
- 判定规则见方案第 4.3 节

## 阶段二：修复

Relay 队列内任务链：

```swift
relay.onData = { data in
    relay.dataTail = Task { [prev = relay.dataTail] in
        await prev?.value
        await session.deliver(data)
    }
}
```

- 捕获列表在串行队列上求值，链序等于到达序；第 n 块先等第 n-1 块投递完成
- `dataTail`、`eventTail` 只在串行队列上读写；数据与事件各一条链
- 无长驻任务，无需 `finish` 或 `deinit` 钩子；`close()` 后 Rust 保证回调静默，链自然排空
- `deliver` 不变，`pending*` 缓冲、订阅冲积压、`session_closed` 分支语义全部保持（AGENTS.md 契约 3）

未采用：AsyncStream 单消费者（`makeStream` 的 SwiftStdlib 5.9 可用性与长驻消费者收尾）；Relay 持有 Continuation（要搬动全部 `pending*` 语义）。

## 回归测试

`TerminalSessionE2ETests` 新增：本地 zsh 写入 `seq 1 20000; echo squall-e2e-end`，收流拼接到结束标记，截取回显行之后按行解析为整数，断言严格递增。输出约 108 KB，至少跨 13 个读泵块。

## 回滚

- 阶段一：`git checkout -- app/Sources/Squall/Session/TerminalSession.swift`
- 阶段二：还原同一文件与测试文件、版本号三处
