# Swift 会话释放路径

基线为 `0ff1790`。以下结论来自源码和历史评审，尚无本轮运行数据。2.0.0 归档任务 `12-19-squall-2-0-0-project-review/implement.md` 第 67 行明确将 M02 留待单独处理。

## 对象所有权

文件为 `app/Sources/Squall/Session/TerminalSession.swift`。

| 行号 | 当前行为 | 对回收的影响 |
| --- | --- | --- |
| 13–24、147–163 | 会话持有 Relay。Relay 的两个闭包同时捕获会话与 Relay，读写各自任务链尾 | 存在回到会话和回到 Relay 自身的两类环。只弱化会话引用仍可能遗留 Relay |
| 144–173 | `start()` 将注册异步排入串行队列。一次 `passRetained` 产生的上下文供事件和数据共用 | `start()` 返回时可能尚未注册。不能按两个回调分别释放，也不能按是否调用过 `start()` 推断注册已经完成 |
| 308–326 | C 回调借用上下文，同步复制数据，再异步提交到 Relay 队列 | Rust 停止回调时，Swift 仍可能有待执行的队列工作和两条任务链 |
| 176–209、280–305 | 主动关闭抑制后续投递。自然结束时先结束旁路流，后续 `close()` 等待两条任务链再结束主流 | 清理需覆盖两条路径。不能在投递 `session_closed` 的任务内等待包含自己的事件链 |

## 业务触发路径

- `app/Sources/Squall/Features/Terminal/TerminalTabView.swift:633–659` 收到终态时交给 `SessionStore` 判定。`deliver` 自身只负责标记状态、结束旁路流并投递事件。
- `app/Sources/Squall/Session/SessionStore.swift:147–192,235–246,306–333,349–355` 覆盖自然结束、重连、取消、槽位消失和失败收尾。等待重连时原槽仍可引用旧会话。替换或清槽后才能断言对象释放。
- 同文件第 397–404、486–500、519–530、556–563、629–655 行覆盖显式断开、关闭标签、建连时槽位消失、缩减布局和移除窗格。移除界面与异步关闭可以先后发生。

## 现有测试与缺口

- `app/Tests/SquallTests/SessionLifecycleTests.swift:77–151,181–276` 检查迟到探针、取消重连、自然退出首尾和先关后启。
- `app/Tests/SquallTests/SquallTests.swift:34–171` 检查主动关闭、两万行顺序和本地终态幂等。第 71 行使用 `/bin/zsh`，执行前须隔离个人启动文件。
- 现有断言能观察流和状态。M02 还需分别对会话和 Relay 做弱引用断言。测试要先退出创建对象的作用域，结束消费者，并释放槽位快照等外部强引用。不能把 `closed == true` 当成对象释放证据。
