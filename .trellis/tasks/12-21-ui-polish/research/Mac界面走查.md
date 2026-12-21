# Mac 界面走查依据

基线 `bf6c4fe`，产品 2.0.0，目标 2.1.0。首轮静态走查后，第二轮使用隔离的 2.0.0 安装版截图。未实测普通鼠标命中、键盘焦点或改造后的原生布局。用户截图只作观察，不在任务记录中保存真实连接信息。

历史截图位于本机 `agent_scripts/tmp/squall-2.0.0-mac-acceptance/`。这些图来自升版前的安装验收。`b11/ui/` 为第 11 批，早期 `ui/` 只用于能够从现有代码核对的表现。从 `ef1e3fd` 到基线，Mac 源码仅 `Core/L10n.swift` 有变更。下列 Swift 路径均相对 `app/Sources/Squall/Features/`。

| 编号 | 场景与观察 | 截图 | 实现依据 |
|---|---|---|---|
| M01 | 连接树名称 12.5 pt，用户名 11 pt。操作悬停后插入用户名之前，文字 11 pt，只加左右 4 pt 内边距。删除与关闭共用叉号。行主体和操作分开，双击手势挂在外层 | 用户图一 | `Connect/ConnectionManagerView.swift:139-141,447-464,498-525,563-599`。书签和非空文件夹删除有确认，空文件夹直接删，见 `:311-318,330-332` |
| M02 | 浅色搜索框提示几乎消失。首页和管理器沿用普通输入框，快速命令使用自绘提示，后者清楚。管理器可按名称、主机、用户过滤，手动收起文件夹后匹配行仍受展开状态限制 | 用户图一、`ui/r02-home2.png`、`ui/r02d-quick.png` | `Connect/HomeView.swift:129-137,226-244`、`Connect/ConnectionManagerView.swift:155-163,259-272,299-322`、`Common/SquallControls.swift:95-133`、`Terminal/QuickCommandSidebar.swift:89` |
| M03 | 快速命令占 26 pt 方框，文字 11 pt，常态整体不透明度 40%，浅色白底贴白终端。距右边 16 pt，多窗格只改变纵向位置。分屏时与窗格关闭并列在同一角，认证遮罩上仍看得到入口 | 用户图二、`ui/r02b-dark.png`、`b11/ui/b11t-r07-zh-split3-filled.png`、`b11/ui/b11t-r03-reconnect-auth.png` | `Terminal/QuickCommandSidebar.swift:445-471`、`Terminal/MainWindowView.swift:191-201,791-797,829-854`。工具按钮位于 `Terminal/TabbarView.swift:42-52,173-244`，终端右键菜单已有快速命令入口，见 `Terminal/TerminalTabView.swift:402-404` 及 `b11/ui/b11t-r07-zh-ctxmenu2.png` |
| M04 | 广播开关 9 pt，决定发往当前标签所有窗格还是聚焦窗格。命令编辑、删除常态不透明度 35%，删除直接调用移除。回车勾选框与发送区分开 | `ui/r02d-quick.png` 及补拍图 14、18 至 20 | `Terminal/QuickCommandSidebar.swift:65-76,179-186,264-319`、`Terminal/MainWindowView.swift:613-625` |
| M05 | 900 pt 窗口扣去 212 pt 左栏、1 pt 分隔后，每侧约 343.5 pt。默认大小、时间、权限及行内边距共 312 pt，图标和间距再占 21 pt，文件名仅余约 10.5 pt，尚未扣滚动条。工具栏也有截断。数据行按设置隐藏大小和时间，表头始终显示 | `ui/r02g-sftp.png`、`ui/r02-sftp-list-big.png` | `Common/DesignTokens.swift:110-124`、`Sftp/SftpViews.swift:105-106,173-174,338-342,408-454,524-562`、`Settings/SettingsDrawer.swift:98-116`、`../Storage/SettingsStore.swift:112` |
| M06 | 连接编辑有 300 pt 固定宽度。跳板行复用小按钮。管理器宽 860 pt，高度按主屏可见高度的 62% 计算，一张小窗口截图中工具条进入红黄绿按钮区域。输入框与行下有明显阴影，阴影来源需单独验证 | `ui/form.png`、`b11/ui/b11t-newhost.png` | `Connect/ConnectionManagerView.swift:69-84,113-116`、`Connect/ManagerFormView.swift:195-219`、`Terminal/MainWindowView.swift:984-1001` |
| M07 | 主机确认图中出现两次 SHA256 前缀。当前 Swift 拼接前缀，Rust 传入格式化后的字符串。新版验收图已有三个决策按钮。交互认证仅显示连接，取消会断开该次连接 | `b11/ui/b11t-r05-save-host.png`、`b11/ui/b11t-r03-reconnect-auth.png` | `Terminal/TerminalTabView.swift:199-232,243-265,277-284`、仓库 `rust/crates/core/src/ssh.rs:111,138`。只涉及展示，核验与信任策略保持原样 |
| M08 | 设置关闭 24 pt 且悬停处理为空，加减 20 pt。标签关闭 16 pt，窗格关闭 20 pt，通用小按钮高 22 pt。遥测不可用提示 10 pt 并降到 70% 不透明度 | 设置见补拍图 02 至 07。`ui/split.png`、`ui/r02b-dark.png` | `Settings/SettingsDrawer.swift:155-170,304-332`、`Terminal/TabbarView.swift:303-316`、`Common/DesignTokens.swift:110-124`、`Terminal/MainWindowView.swift:843-853`、`Sftp/SftpViews.swift:481-507`、`Terminal/RailView.swift:191-198` |
| M09 | 传输卡高 52 pt 的行中，操作带高 18 pt，文字按钮 11 pt。冲突弹窗底部重命名提示与对应动作距离远，覆盖最醒目 | `ui/r02g-upload-done.png`、`ui/r02b-conflict.png`，操作带根据代码 | `Sftp/TransferFloatView.swift:139-168,355-372`、`Sftp/SftpDialogs.swift:42-62` |
| M10 | 隧道摘要与运行地址并排，地址换行，三个操作挤在右侧。隧道面板固定 480 pt 宽、阴影不透明度 45%，亮色通用弹层为 15% | `ui/r02f-tunnel-started.png` | `Tunnel/TunnelPanel.swift:209-212,238-275`、`Common/DesignTokens.swift:63-70` |
| M11 | 中英文三分屏的最窄空窗格中，两枚并排按钮都只显示省略号。双栏较宽时可以完整显示 | `b11/ui/b11t-r07-zh-split3-empty.png`、`b11/ui/b11t-r07-en-split3-empty.png`、`ui/split.png` | `Terminal/PaneGuideView.swift:15-26,41-48`，间距 10 pt，按钮左右各 14 pt |
| M12 | 分屏面板右缘贴窗口，卡片文字小，阴影叠在一起。磁贴为 72 × 44 pt，标签 9.5 pt | `b11/ui/b11t-r07-zh-splitmenu.png` | `Terminal/SplitPresetPicker.swift:14-21,38-48,57-67`、`Terminal/MainWindowView.swift:348-356` |
| M13 | 同一画面顶部的断开提示遮住了标签，下方显示连接失败，中央重试卡片再次提示断开。需保留真实错误原因 | `b11/ui/b11t-r03-overlay.png` | `Terminal/TerminalTabView.swift:495-511`、`Common/Toast.swift:75-81`、`Terminal/ReconnectOverlayView.swift:16-39` |
| M14 | 没有任何主机时，首页仍展示搜索、全部与最近切换，以及两处新建主机和两处管理器入口。主按钮要求先打开管理器，直接新建反而是次按钮 | `b11/ui/b11t-home.png` | `Connect/HomeView.swift:67-77,92-115,184-204`、`Terminal/MainWindowView.swift:67-70` |

相关约束见 `.trellis/spec/macos/swiftui-and-state.md` 与 `.trellis/spec/macos/l10n-and-theme.md`。静态测算只说明布局压力，不能代替装机操作。Windows 本轮没有实机走查。

## 2.0.0 安装版补拍

本机目录 `agent_scripts/tmp/ui-polish-210/r1/ui/`。在隔离实例中使用演示数据，未发起真实主机连接。主会话逐张读取 33 个文件，含重复、过渡及未命中操作的画面。按画面而非文件名判定。均为 1280 × 800 的中文浅色窗口。下列为可复核的补充观察。

| 图号 | 实际画面 | 判断与建议 |
|---|---|---|
| 01、08 至 12、16 | 前几张是空首页，16 为有主机首页 | M02、M14。宽窗口下搜索提示依然看不清。只有一个主机时，账号和地址之间有较大留白 |
| 02 至 07 | 设置折叠、终端、连接、通用、部分 SFTP 字段。07 未显示最后一个分区的内容 | M08。折叠标题「连接」和「连接与重连」难区分。第二组实际为超时与保活，末组按代码为代理与重连。06 中长路径末尾不可见。见 `Settings/SettingsDrawer.swift:24-37,86-92,131-141,222-233`、`../Core/L10n.swift:86,97-98,367` |
| 13、17、14、15、18 至 20 | 本地终端、空侧栏、新建命令、非空侧栏和编辑弹窗 | M03、M04。命令勾选框没有常显含义，编辑删除像禁用。填入内容后弹窗只剩三个值，文件夹用途不明确。`Terminal/QuickCommandSidebar.swift:288-313,345-357` 用悬停帮助与占位符。补充常显回车标识和字段标签 |
| 21 至 27 | 列表、选中行、新建、跳板链及高级。22 和 23 均未打开编辑 | M01、M06。蓝框选中后操作不常显。弹层内选中行和输入框有明显灰影。26 中出现「保活 跟随全局 秒」，空值应省去单位。见 `Connect/ManagerFormView.swift:238-245` |
| 28 至 33 | 管理器仍在前景，分屏预设及收缩确认与其叠放。31 右侧空窗格出现「本地…」 | M11、M12。1280 宽时也有截断。定向事件下可见浮层叠放，尚未证实普通鼠标可穿透。按 `Terminal/MainWindowView.swift:94-96,138-145,339-359` 复核，先列入验收，未复现不改互斥行为 |

右键菜单、重连、认证、隧道、SFTP 文件列表和窄窗双语使用上轮验收图。HTML 的深色截图是方案示意。
