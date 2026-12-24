# 2.1.3 双端私钥文件选择执行记录

## 方案评审

核对新建及编辑入口、窗口归属、取消和连点行为、草稿切换及现有保存流程。未发现阻塞项。按 [设计方案](design.md) K01 至 K03 实施，保持版本号和依赖不变。

## 实施结果

- macOS 在 ManagerFormView.swift 使用窗口附属 NSOpenPanel，在 L10n.swift 增加中英文提示。只向仍在编辑的私钥草稿写回文件路径。
- Windows 在 ManagerView.tsx 使用现有对话框插件。KeyPathField 随表单和认证方式切换卸载，清除旧回调。styles.css 限定路径行布局，L10n.ts 提供选择和失败提示。
- 不改动存储、SSH 认证和共享核心。回退时可分别撤销以上两个平台对应的界面及文案改动。

## 验证范围

- git diff --check 通过。
- Mac 的 swift build 调试构建通过。构建输出包含 SwiftTerm 平台判断、TransferQueue 隔离和核心静态库最低系统版本的警告。
- 双端代码评审未发现阻塞问题。Mac Release 构建通过，已安装到 /Applications/Squall.app，版本 2.1.3。系统环境下签名与证书身份核验通过，安装目录与 app/dist/Squall.app 逐文件一致。
- Windows 前端缺少 node_modules，未安装依赖，未执行 npm run build。
- 未运行单元测试。

## 验收与归档

用户确认 macOS 2.1.3 安装版手动验收通过。Windows 已同步代码并完成静态评审，未编译、未实机验收。按用户要求在上述验证范围内归档，保留[双端验收清单](design.md)。
