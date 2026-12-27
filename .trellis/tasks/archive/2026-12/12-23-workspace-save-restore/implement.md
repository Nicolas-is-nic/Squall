# 执行与验收

1. 对照 W1 至 W5 审查设计，核对空槽、异步建连、损坏数据和覆盖取消路径。激活既有任务，由主模型独立开发和验证。
2. 实现 macOS 快照、GRDB 持久化、槽位恢复和窗口入口。用隔离数据库验证往返、错误和会话生命周期。
3. 实现 Windows 类型、宿主读写、恢复映射与窗口交互，核对事件键、焦点和中英文。同步两端版本。
4. 用 `swift build --build-tests` 构建并在隔离环境中直接运行 XCTest 选定套件。执行无需依赖的 `node --test` 源码测试及 `git diff --check`。Windows 编译、打包只允许 GitHub Actions，未运行的项目单列。不得连接真实主机或修改个人凭据。
5. 复审两端实现、记录同步和验证结果、更新规范。回滚时撤回功能改动，保留本机快照和原书签库。检查暂存差异，归档、提交并推送当前分支。

## 执行记录

- 主模型独立完成方案、评审、开发与测试。复审后修订凭据加载期间的打开条件、创建失败回空槽和侧栏操作区高度。Swift 编译器无法在限定时间内检查原有主窗口长表达式，拆出窗口主体和部分浮层后通过构建。
- macOS 使用独立 HOME、CFFIXED_USER_HOME、TMPDIR 和 ZDOTDIR，清空继承环境，书签测试禁用旧钥匙串。WorkspaceTests 6 项、BookmarkRepairTests 6 项、BrandL10nTests 5 项、PaneOwnershipTests 6 项、SessionLifecycleTests 11 项、SplitAndOrderTests 12 项，共 46 项通过。混合恢复用本地进程代替真实 SSH，核对来源、回填时机和空槽。未执行完整 Swift 套件。
- `./scripts/build-app.sh` 完成 Release 构建、签名和安装，安装版 2.4.0 严格验签通过，Mach-O UUID 和代码段哈希与构建产物一致。隔离启动日志显示窗口数为 1，启动采样时尚无主窗口，核对工作区表已创建。链接器提示部分既有 Rust 对象的目标系统为 macOS 14，高于应用最低版本 13，未在 13 上实测。
- Windows 执行 `node --test app-windows/tests/*.test.mjs`，62 项通过，含工作区 3 项。新宿主模块通过 `rustfmt --edition 2021 --check`。核对命令注册、字段与文案。遵守本地限制，未安装依赖、执行 TypeScript 类型检查、编译、运行宿主单测或打包。未触发 GitHub Actions。
- 双端未做真实主机、主机密钥、多因素认证与完整界面点击验收。保留现有连接事件通道和交互。
