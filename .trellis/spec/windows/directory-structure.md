# 目录结构

## 路径与职责

| 路径 | 放什么 |
|---|---|
| `app-windows/src/main.tsx` | 入口，挂载 `App` 并设置窗口标题 |
| `app-windows/src/App.tsx` | 主控：标签、设置、书签等窗口级状态与跨面板回调 |
| `app-windows/src/TerminalPane.tsx` | xterm 封装、事件订阅、重连状态机、终端主题表 |
| `app-windows/src/types.ts` | 与宿主数据结构对应的类型 |
| `app-windows/src/L10n.ts` | 双语字典与 `useT` |
| `app-windows/src/styles.css` | 全部样式与主题令牌 |
| `app-windows/src/useTransferQueue.ts` | 窗口级传输队列 hook |
| `app-windows/src/ExternalEdit.ts` | 外部编辑登记表与冲突续体 |
| `app-windows/src/SplitLayout.tsx`、`app-windows/src/SplitChrome.tsx` | 分屏布局树计算；预设与分隔条外观 |
| `app-windows/src/ManagerView.tsx` 等功能文件 | 按功能一文件：`HomeView.tsx`、`SftpPanel.tsx`、`SettingsDrawer.tsx`、`TunnelPanel.tsx`、`QuickCommands.tsx`、`TelemetryRail.tsx`、`TransferFloat.tsx` |
| `app-windows/src-tauri/src/lib.rs` | 命令包装与注册、插件与共享状态装配 |
| `app-windows/src-tauri/src/session_hub.rs` | 会话注册表、写线程、数据泵、事件转发 |
| `app-windows/src-tauri/src/store.rs` | 书签、文件夹、设置、隧道、快速命令的 JSON 持久化 |
| `app-windows/src-tauri/src/localfs.rs` | 本地文件系统命令 |
| `app-windows/src-tauri/src/logging.rs` | 按天滚动的文件日志 |
| `app-windows/src-tauri/Cargo.toml` | 宿主依赖，`squall-core` 走路径依赖 |
| `app-windows/src-tauri/tauri.conf.json` | 窗口、CSP、打包配置 |
| `app-windows/src-tauri/capabilities/default.json` | 前端可用能力白名单 |
| `app-windows/public/fonts/` | 打包字体 |

## 放置规则

| 规则 | 依据 |
|---|---|
| 前端一个功能一个文件，平铺在 `app-windows/src/`，不建子目录；不含 JSX 的纯逻辑用 `.ts` | `app-windows/src/ExternalEdit.ts`、`app-windows/src/useTransferQueue.ts` |
| 宿主新模块在 `app-windows/src-tauri/src/lib.rs` 顶部 `mod` 声明，命令仍统一在 `lib.rs` 包装并注册 | `app-windows/src-tauri/src/lib.rs` |
| 共享核心的改动写在 `rust/crates/core/`，不在宿主里复制实现 | `app-windows/src-tauri/Cargo.toml` 的 `squall-core` 依赖 |
| 安装包图标从 `app/Assets/AppIcon.icns` 提取生成，不用 Tauri 默认图标 | `app-windows/src-tauri/tauri.conf.json` 的 `bundle.icon`；AGENTS.md 契约 24 末条 |
