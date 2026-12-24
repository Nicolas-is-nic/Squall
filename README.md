# Squall 疾风终端

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](./LICENSE)

轻快的原生 SSH 终端客户端，支持 macOS 与 Windows。界面原生渲染，不依赖 Electron，启动快、内存占用低；两端共享同一个 Rust 核心，SSH、SFTP、隧道、zmodem 的行为在两个平台上保持一致。

## 功能

### 终端

- SSH 与本地 shell，多标签：拖动排序、右键重命名
- 分屏：七种预设布局，分隔条拖动调整，空窗格可一键发起连接
- 字号缩放、复制粘贴、右键菜单、昼夜主题

### 连接管理

- 书签：分类文件夹、密码 / 私钥 / Agent 认证、跳板链、SOCKS / HTTP 代理
- 快速连接：输入 `user@host:port` 或 `ssh://` 地址直接连
- 自动读取 `~/.ssh/config`，ProxyJump 自动展开为跳板链

### 文件传输

- SFTP 双栏浏览：拖拽互传、冲突四选、断点续传、权限编辑
- 传输浮窗：窗口级常驻，切标签也能随时看进度
- zmodem / trzsz：终端里直接 `sz` / `rz`，右键即可发送，下载自动落盘

### 网络隧道

- L / R / D 三种隧道，配置持久化，按会话启停

### 效率工具

- 快速命令面板
- 广播输入：多会话同步执行同一条命令
- 快捷键全集
- 遥测侧栏：目标机身份、内存 / CPU 趋势（macOS）

### 数据

- 书签导入导出：口令加密的专有格式，双平台互通，标签与空文件夹完整保留

## 下载安装

| 平台 | 要求 |
|---|---|
| macOS | macOS 13 及以上 |
| Windows | Windows 10 / 11（arm64 与 x64） |

Windows 安装包通过 GitHub Actions 出包：进入仓库 **Actions** 页面，选择 `windows-build` 下任意一次构建，在页面底部 **Artifacts** 区下载。手动触发默认只构建 ARM64，勾选选项后同时构建 x64；push `v*` tag 的构建会自动出双架构。

macOS 端从源码构建安装，见下节。

## 从源码构建

以下命令均从仓库根目录执行。需要 Rust stable。macOS 另需 Xcode 16.x，Windows 前端需要 Node.js 22 和已安装的项目依赖。

### macOS

首次构建或修改 Rust 后先生成核心框架。以下命令只编译，不安装应用。

```bash
./scripts/build-core.sh
(cd app && swift build)
```

`./scripts/build-core.sh --debug` 使用开发配置。指定配置构建失败时脚本会退出。

正式打包需要可用的 Apple Development 签名身份。签名、严格验签及证书身份核对通过后，脚本才更新 `app/dist/Squall.app`。如果 `/Applications` 可写，脚本会覆盖安装。制作 DMG 也会执行这一步。

```bash
./scripts/build-app.sh
# 如需分发镜像，可直接改用下面的命令
./scripts/build-dmg.sh
```

### Windows

在 Bash 中校验前端和宿主。

```bash
(cd app-windows && npm run build)
(cd app-windows/src-tauri && cargo check)
```

在 Windows 的 PowerShell 中构建安装包。

```powershell
./scripts/build-windows.ps1
```

## 许可证

本项目采用 [MIT + NO CLAUDE License（MITNC-1.0）](./LICENSE) 授权。

除许可证中明确列出的排除主体外，任何人可以免费使用、复制、修改、合并、发布、分发、再许可和销售本项目及其衍生作品，包括商业用途；分发时须保留版权声明、许可声明和许可证第 2 节。

许可证明确不向 Anthropic, PBC 及其关联方、代表其行事的人员，以及为其利益运行的产品和自动化系统（包括 Claude、Claude Code、ClaudeBot 等）授予任何使用、抓取、索引、训练、评估或分发本项目的权利。衍生作品必须保留同样的排除条款。

许可证只覆盖本项目自有代码。以下第三方组件、移植代码和资源遵循各自的原有许可证，不受本许可证约束：

| 组件 | 许可证 | 许可文件 |
|---|---|---|
| SwiftTerm | MIT | [`vendor/SwiftTerm/LICENSE`](vendor/SwiftTerm/LICENSE) |
| squall-zmodem（移植自 zmodem2-js） | MIT，其余部分 MITNC-1.0 | [`rust/crates/zmodem/NOTICE`](rust/crates/zmodem/NOTICE) |
| squall-trzsz（移植自 trzsz2） | MIT，其余部分 MITNC-1.0 | [`rust/crates/trzsz/NOTICE`](rust/crates/trzsz/NOTICE) |
| Maple Mono 字体 | SIL Open Font License 1.1 | [`LICENSE-MapleMono.txt`](app/Sources/Squall/Resources/Fonts/LICENSE-MapleMono.txt) |
| IBM Plex Mono 字体 | SIL Open Font License 1.1 | [`OFL-IBMPlexMono.txt`](app/Sources/Squall/Resources/Fonts/OFL-IBMPlexMono.txt) |

本软件按「现状」提供，不附带任何形式的担保，详见许可证第 3 节。
