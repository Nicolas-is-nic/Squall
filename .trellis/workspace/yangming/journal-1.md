# Journal - yangming (Part 1)

> AI development session journal
> Started: 2026-12-09

---



## Session 1: 填充 Trellis 项目规范并归档 bootstrap 任务
<!-- trellis-session: v=2 fp=5a74c5652a15d95a -->

**Date**: 2026-12-09
**Task**: 00-bootstrap-guidelines（已归档至 `.trellis/tasks/archive/2026-12/`）
**Branch**: `main`

### Summary

把 .trellis/spec/ 从模板占位改写为按仓库边界划分的 core、macos、windows 三层加两份项目专用指南，同步 AGENTS.md 与任务记录后归档 00-bootstrap-guidelines。

### Main Changes

- 删除模板层 backend/ 与 frontend/（共 13 份占位），新增 core/ 4 份、macos/ 6 份、windows/ 5 份，改写 guides/ 3 份；每份不超过 80 行，每条规则指向真实文件路径，AGENTS.md 已有约定只引用不重写
- AGENTS.md：Windows 端 React 版本由 18 改为 19（依据 app-windows/package.json），zmodem 与 trzsz 两个 crate 的 M4 占位改为实际职责
- 任务记录：prd.md 勾选完成项并换成实际文件表，task.json 的 relatedFiles 指向新层；任务已归档到 .trellis/tasks/archive/2026-12/

### Git Commits

本条记录与本次规范改动同处一个提交（`.trellis/` 首次纳入版本控制），条目内无法引用自身提交号；提交信息见 `git log -- .trellis/workspace/yangming/journal-1.md`。

### Testing

- [OK] spec 终检：占位文本与 Trellis 自身项目泄漏关键词零命中，各 index.md 链接与实际文件一致，规则引用的仓库路径全部存在
- [OK] get_context.py --mode packages 识别到的层为 core、macos、windows
- 未改产品代码，未运行 cargo、swift、npm 的构建与测试

### Status

[OK] **Completed**

### Next Steps

- AGENTS.md 被根 .gitignore 忽略，spec 对它的引用在其他克隆上会落空，需决定是否纳入版本控制
- .pi/ 被根 .gitignore 忽略，Trellis 的 pi 扩展与 agent 定义不在版本控制内，换机器需重跑 trellis init
- 后续任务在 implement.jsonl 与 check.jsonl 中引用新层路径 .trellis/spec/<层>/index.md
