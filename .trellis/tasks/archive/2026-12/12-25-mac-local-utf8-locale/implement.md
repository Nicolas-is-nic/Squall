# 本地终端中文回显修复执行记录

## 计划

- [x] 评审方案与需求，确认兼容性和测试可行性后启动开发。开发、测试均使用 `opencode-go/deepseek-v4.1-flash`，推理强度 `high`。
- [x] 修改 `app/Sources/Squall/Core/SquallCore.swift` 本地工厂和对应注释。保留 `TERM`、shell 和 SSH 行为。新增 `app/Tests/SquallTests/LocalTerminalLocaleTests.swift`。
- [x] A1 验证缺失、空值、混合、显式配置、冲突、无关变量、自定义 `TERM`、本地与 SSH 配置编码。确认生产工厂使用同一规则。
- [x] A2 通过 `TerminalSession` 在独立 PTY 中以非交互 `/bin/zsh -f -c` 检查字符计数与字符环境。只在子进程配置中控制初始三项，分别比较无补值、仅补 `LC_CTYPE` 的结果。超时有界，成功或失败都关闭会话。
- [x] 独立复核改动范围、编码与隔离，记录构建和回归结果。若新建本地会话行为异常，回退本地工厂和测试变更。
- A3 至 A6 按用户确认的本机手测结果归档。新标签、空窗格、克隆、输入、粘贴、光标、退格、原始字节、英文命令和已有 UTF-8 环境未逐项确认，未计为全部通过。

## 验证范围

在 `app/` 下用 `swift build` 和 `swift test --filter LocalTerminalLocaleTests`。仅运行隔离的本地专项，避免命中会修改真实偏好或凭据的其他套件。禁止修改父进程环境、用户启动文件或读取真实凭据。临时数据仅放在 `agent_scripts/tmp/` 的独立子目录。检查 `git diff --check` 和新增文件。产品版本维持 2.1.3。

## 实施与复验

独立方案评审通过，开发与复核均使用 `opencode-go/deepseek-v4.1-flash`，推理强度 `high`。工作分支 `dev`，任务合并目标为 `main`，未执行合并。

`SessionConfigSwift.localEnvironment(processEnvironment:term:)` 在三项全空或缺失时追加一项 `LC_CTYPE=en_US.UTF-8`。原有 shell、参数及 `TERM` 保持不变。检查阶段将 PTY 补值组改为使用生产函数的输出，并改为收到结尾标记才结束读取，避免分块截断。

| 验证 | 结果 |
| --- | --- |
| `swift build --disable-automatic-resolution` | 通过。保留既有 `ScEvent.payload`、`TransferQueue.defaultHistoryURL` 和 macOS 链接版本警告 |
| `swift test --disable-automatic-resolution --filter LocalTerminalLocaleTests` | 4 项通过，0 失败。覆盖 12 组配置、本地工厂、SSH 编码和真实 PTY |
| 通过 `/usr/bin/env -u LC_ALL -u LC_CTYPE -u LANG` 启动同一专项 | 相同 4 项再次通过，0 失败 |
| 真实 PTY 对照 | 三项清空时为 `US-ASCII`，zsh 将「你好」计为 6。仅补字符类别后为 `UTF-8`，计为 2。两组均保留 `TERM` |
| 格式与任务上下文 | `git diff --check` 和 `task.py validate` 通过，新增测试文件未见行尾空格或冲突标记 |

测试仅读取 `terminalType`，未写入真实偏好，未调用书签、凭据或传输存储。未运行全量 Swift 套件。

## 本机安装

经用户授权，从 `dev` 的 `63bd094` 加本次未提交修复构建 Release 版 2.1.3。旧版移入废纸篓，新版安装至 `/Applications/Squall.app`。签名身份和安装包严格签名检查通过，安装目录与 `app/dist/Squall.app` 递归比较无差异。主程序 SHA-256 为 `4b1040bb3e2d14582077d845ad3437d1a42f2c4060fdfa61347f062a304ca2b2`。

用户确认本机 2.1.3 修复版手动测试正常。使用同一份签名应用生成 `app/dist/Squall-2.1.3-arm64.dmg`，未重新编译。镜像校验与挂载后的签名检查通过，包内应用与本机安装版逐文件一致。DMG 的 SHA-256 为 `35539ec9b6848d70b9b048350f5fe9126090c944f32671261f718759d451f12a`。

## 归档结论

2026-12-25 按用户要求归档，版本维持 2.1.3。Windows 独立构造本地会话，本次未改动共享核心和 SSH，无需跨端同步。Issue #5 报告者尚未在原环境复验，归档不代表该机器已通过验收。
