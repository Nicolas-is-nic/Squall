# 修复 macOS 本地终端中文输入回显乱码（Issue #5）

目标版本沿用 2.1.3，不升版。修复包的文件摘要见[执行记录](implement.md)。

## 目标

用户从 macOS 图形界面打开 Squall 本地终端后，无需修改 shell 配置或另起 zsh，就能正常输入、粘贴和编辑中文。

## 复现证据

[Issue #5](https://github.com/Nicolas-is-nic/Squall/issues/5) 的报告者在 macOS arm64 上使用本地 zsh。输入「你好」时命令行回显乱码，英文输入正常。报告者未提供客户端版本。

- 出现乱码时，`locale` 显示 `LANG=""`、`LC_CTYPE="C"`、`LC_ALL=`，zsh 的 `MULTIBYTE=on`。
- `printf '%s' '你好' | od -An -tx1` 输出 `e4 bd a0 e5 a5 bd`，与「你好」的 UTF-8 字节一致。
- 执行 `LC_ALL=en_US.UTF-8 /bin/zsh` 后，连续两次输入 `echo 你好`，回显和输出均正常。

在 `dev` 基线 `63bd094`，`app/Sources/Squall/Core/SquallCore.swift:144-148` 只显式传入 `TERM`，`rust/crates/core/src/session.rs:213-222` 只为 `TERM` 提供默认值。现有证据支持将问题定位到本地 zsh 的字符环境，尚未查明报告者机器上环境变量为空的具体来源。

## 范围与约束

- 限于 macOS 本地终端在未配置字符环境时的默认行为。保留已有的有效 UTF-8 设置及终端类型设置。
- 不改动用户的 shell 启动文件、SSH 会话、Windows 客户端或 SwiftTerm 源码。

## 验收标准

用户确认本机安装版手动测试正常，并要求按现有证据归档。以下为原验收标准，未逐项确认。配置与 PTY 自动化结果见[执行记录](implement.md)，报告者原环境未复验。

- 在未设置或留空 `LANG`、`LC_CTYPE`、`LC_ALL` 的环境下，新建本地 zsh 会话即可正常输入和粘贴「你好」。按回车前回显完整，执行 `echo 你好` 后输出「你好」。
- 在中英文混排命令中移动光标、退格和重新输入时，字符与光标位置一致，无残留乱码。
- 复核「你好」的原始字节与上述记录一致，英文命令输入和执行正常。
- 已有有效 UTF-8 字符环境的用户打开本地终端后，原有字符环境和 `TERM` 设置保持不变。
