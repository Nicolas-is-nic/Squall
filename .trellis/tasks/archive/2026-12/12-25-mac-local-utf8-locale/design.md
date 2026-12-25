# macOS 本地终端字符环境

基线为 `dev` 的 `63bd094`，产品版本沿用 2.1.3。配置对照表见[本地会话字符环境](../../../../spec/macos/c-abi-bridge.md#macos-本地会话字符环境)。本地方案保存在 `agent_docs/archive/2.1.3-Mac端-本地终端中文回显改造方案.md`。

## 配置约定

`SessionConfigSwift.local()` 读取进程环境，将环境字典和现有 `term` 交给无副作用的函数生成 `env`。`LC_ALL`、`LC_CTYPE`、`LANG` 全部缺失或为空时，在 `TERM` 后追加 `LC_CTYPE=en_US.UTF-8`。其中任一非空时，仍仅下发 `TERM`，保留显式的 `C`、`POSIX` 和已有 UTF-8 配置。其他环境键不参与判断，不复制到会话配置。

`TerminalSession` 使用既有 JSON 编码，Rust 将键值对覆盖到子进程继承环境。新标签和空窗格共用工厂，克隆复用配置。保留 shell 路径和参数，不修改进程环境或启动文件。共享核心、Windows、SSH 及 SwiftTerm 不变。

## 取舍与回退

`LC_CTYPE` 只影响字符类别。设置 `LANG` 也会影响未配置的其他类别，强制 `LC_ALL` 会覆盖已有设置。新增的 `LC_CTYPE` 优先于启动文件随后指定的 `LANG`，启动文件也可以重新设置字符类别。报告者的 `locale` 输出未单独证明三项原始导出值，报告者原环境的复验情况见[执行记录](implement.md)。

回退时恢复本地工厂及配套测试，重开本地会话即可。无数据迁移。
