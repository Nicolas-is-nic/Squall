# Windows端终端粘贴修复：右键粘贴失焦与Ctrl+Shift+V重复粘贴

## Goal

修复 Windows 端 v1.3.2 的两个终端粘贴缺陷，让用户粘贴命令后可以直接回车执行、快捷键粘贴只出现一次：

- 右键菜单「粘贴」后终端失焦（光标空心，回车无效，需先用鼠标点击终端）
- Ctrl+Shift+V 粘贴出两条相同内容

## Background

- 来源：用户使用反馈（2026-12-09），arm64 与 x64 构建均复现；复制两条路径（右键「复制」、Ctrl+Shift+C）正常
- 平台：`app-windows/`（Tauri 2 + React 19 + xterm.js 6.0.0），缺陷全部在前端 `app-windows/src/TerminalPane.tsx`，与 Rust 核心、CPU 架构无关
- 设计与证据：`agent_docs/archive/1.3.2-Windows端-终端粘贴修复改造方案.md`（含 file:line 证据链、未采用方案、验收清单、Mac 同步清单）
- 根因摘要：
  - 失焦：右键菜单各条目与遮罩只 `setCtxMenu(null)`，「粘贴」再异步 `term.paste`，没有 `term.focus()`；点击按钮使焦点离开 xterm 的 textarea，菜单卸载后焦点落到 `document.body`
  - 重复：自定义按键处理器对 Ctrl+Shift+V 手动粘贴后 `return false`，但 xterm 对 `false` 只跳过自身处理、不调用 `preventDefault()`，WebView2 原生「纯文本粘贴」事件被 xterm 再粘一次
- 用户拍板（2026-12-09）：版本号 1.3.2；Trellis 单任务；D-W1 选 A（补 `preventDefault()`）；D-W2 选全部关闭点回焦；D-W3 选仅 Windows 升级，Mac 保持 1.3.1

## Requirements

- R1 右键菜单关闭后终端回焦：全部 10 处关闭点（遮罩点击、遮罩右键、复制、粘贴、清屏、Zmodem 发送、trzsz 发送、快速命令、广播、取消传输）统一经 `closeCtxMenu()` 收起菜单并 `term.focus()`；焦点回到右键所在窗格的终端，光标实心，后续按键直接进入终端
- R2 Ctrl+Shift+V 只粘贴一次：V 分支在 `return false` 前补 `event.preventDefault()`，保留手动 `readText().then(term.paste)`；修正「返回 false」语义的头注释
- R3 版本号 1.3.2 仅 Windows 六处同步（`package.json`、`package-lock.json` 两处、`src-tauri/Cargo.toml` 含 `Cargo.lock`、`tauri.conf.json`、`src/RailView.tsx`）；Mac 保持 1.3.1，在仓库根 AGENTS.md「当前版本」段注明两端暂不一致及原因
- R4 不改变现有行为：右键「复制」、Ctrl+Shift+C、Ctrl+Shift+K、Ctrl+V、右键菜单条目与样式均保持现状
- R5 代码注释与日志只用中文；不新增 UI 文案（无 L10n 变更）
- R6 广播弹窗关闭后终端回焦（用户 2026-12-09 追加）：`BroadcastSheet` 挂载时记下打开前的焦点元素，卸载清理里还回去；不改 props、不加文案

## Acceptance Criteria

- [x] 右键「粘贴」后命令只出现一次，光标实心，不点击终端直接回车可执行命令
- [x] Ctrl+Shift+V 粘贴的命令只出现一次（单行与多行文本各验一次），光标实心
- [x] Ctrl+V 仍只粘贴一次；Ctrl+Shift+C 复制内容正确；Ctrl+Shift+K 清屏正常（回归）
- [x] 右键「复制」「清屏」、点击遮罩关闭后光标实心
- [x] 右键「Zmodem 发送」「trzsz 发送」「快速命令」「取消传输」功能正常，关闭后可直接键入
- [x] 右键「广播」弹窗正常打开；取消、发送、点遮罩、Esc 关闭后光标实心、可直接键入（追加修复）
- [x] 分屏下在窗格 B 右键粘贴后，焦点在窗格 B
- [x] `cd app-windows && npm run build` 通过；`cd app-windows/src-tauri && cargo check` 与 `cargo test` 通过
- [x] 版本号 1.3.2 在 Windows 六处一致
- [x] 仓库根 AGENTS.md「当前版本」段已注明两端版本（Mac 后于同日另一任务升至 1.3.2；该文件被 gitignore，仅本地）
- [x] 方案文档第 8 章 Mac 同步清单逐条回填

## Out of Scope

- 复制逻辑与 Ctrl+Shift+C / Ctrl+Shift+K 分支（现状无可见问题）
- Ctrl+V 路径、xterm 版本与构造参数、右键菜单条目与样式
- 共享 Rust 核心、事件信封、Tauri 宿主业务代码
- Mac 端代码与版本号（粘贴逻辑为原生 NSMenu + 响应链，无同类缺陷；版本号按 D-W3 保持 1.3.1）
