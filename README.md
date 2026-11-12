# Squall 疾风终端

原生 SSH 终端客户端，双客户端共享同一个 Rust 核心库：macOS 走原生 Swift（SwiftUI + AppKit + SwiftTerm），Windows 走 Tauri 2（React + xterm.js）。个人自用项目，功能行为以 Electerm 5.3.14 为对齐基准。

## 功能

- **终端**：SSH / 本地 shell，多标签（拖动排序、右键重命名）、分屏（七种预设布局、分隔条拖动、空窗格引导）、字号缩放、复制粘贴、右键菜单、昼夜主题
- **连接**：书签管理（分类文件夹、密码/私钥/Agent 认证、跳板链、SOCKS/HTTP 代理）、快速连接（`user@host:port` / `ssh://`）、`~/.ssh/config` 只读分组（ProxyJump 自动展开为跳板链）、单实例锁
- **传输**：SFTP 双栏（拖拽互传、冲突四选、断点续传、权限编辑）、窗口级传输浮窗（跨标签常驻）、zmodem / trzsz 接管（右键发送、自动落盘下载目录）
- **网络**：L / R / D 三种隧道（持久化配置、按会话启停、状态事件回流）
- **效率**：快速命令面板、广播输入（多会话同步执行）、快捷键全集、遥测侧栏（macOS：目标身份 + 内存/CPU 趋势）
- **数据**：书签导入导出（口令加密 SQEXPORT 二进制格式，双平台互通，含 tags 与空文件夹保真）

## 平台

| 平台 | 技术栈 | 打包产物 |
|---|---|---|
| macOS 13+ | Swift 6 / SwiftUI + AppKit / SwiftTerm v1.20.0 / GRDB 7 | `Squall.app`（SPM 构建） |
| Windows 10/11 | Tauri 2 / Rust / React 18 / xterm.js | NSIS 安装包（arm64 与 x64） |

共享核心：`rust/crates/core`（russh + portable-pty + russh-sftp），macOS 经 C ABI（xcframework）桥接，Windows 经 Tauri command 直接调用。

## 构建

依赖：Node 22、Rust stable、（macOS）Xcode 16.x。

```bash
# 构建 Rust 核心（macOS 端改任何 .rs 后必须先跑，否则 Swift 链接旧静态库）
./scripts/build-core.sh

# macOS 客户端：构建并安装到 /Applications
cd app && swift build        # 仅编译校验
./scripts/build-app.sh       # release 构建 + 装包（验收一律用装好的包）

# Windows 客户端：本机校验
cd app-windows && npm install && npm run build
cd src-tauri && cargo check

# Windows 安装包：由 GitHub Actions 出包（手动触发或 push v* tag）
# 本机打包（需 Windows 机器）
scripts/build-windows.ps1
```

## 目录结构

```
ssh-client/
├── rust/crates/core/      # squall-core：PTY/SSH/SFTP/隧道/zmodem 会话核心
├── common/                # 事件信封 schema + 错误码表（两端共享契约）
├── app/                   # macOS 客户端（SwiftPM executable）
├── app-windows/           # Windows 客户端（Tauri 2 + React）
├── vendor/SwiftTerm/      # SwiftTerm v1.20.0 快照
└── scripts/               # 构建/打包/基准脚本
```

## CI

GitHub Actions（`.github/workflows/windows-arm64.yml`）：

- 手动触发：默认只构建 ARM64 安装包，勾选后同时构建 Intel x64
- push `v*` tag：双架构安装包一起出
- push 到 main 不触发（额度友好）

产物在对应 run 页面底部的 Artifacts 区下载。
