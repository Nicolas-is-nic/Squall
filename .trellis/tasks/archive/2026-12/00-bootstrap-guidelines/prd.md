# Bootstrap Task: Fill Project Development Guidelines

**You (the AI) are running this task. The developer does not read this file.**

The developer just ran `trellis init` on this project for the first time.
`.trellis/` now exists with empty spec scaffolding, and this bootstrap task
exists under `.trellis/tasks/`. When they want to work on it, they should start
this task from a session that provides Trellis session identity.

**Your job**: help them populate `.trellis/spec/` with the team's real
coding conventions. Every future AI session — this project's
`trellis-implement` and `trellis-check` sub-agents — auto-loads spec files
listed in per-task jsonl manifests. Empty spec = sub-agents write generic
code. Real spec = sub-agents match the team's actual patterns.

Don't dump instructions. Open with a short greeting, figure out if the repo
has any existing convention docs (CLAUDE.md, .cursorrules, etc.), and drive
the rest conversationally.

---

## Status (update the checkboxes as you complete each item)

- [x] Fill core guidelines (Rust shared core, `.trellis/spec/core/`)
- [x] Fill macOS guidelines (Swift client, `.trellis/spec/macos/`)
- [x] Fill Windows guidelines (Tauri host and React frontend, `.trellis/spec/windows/`)
- [x] Rewrite thinking guides for this project (`.trellis/spec/guides/`)
- [x] Add code examples (every rule cites real repository file paths)

---

## Spec files populated

The template's `backend/` and `frontend/` layers do not match this repository
(desktop clients sharing a Rust core; no server backend, no web frontend), so
both were deleted and replaced by layers named after the real code boundaries.
Layer names are free-form: Trellis scans `.trellis/spec/` directories and only
`guides` is a fixed name.

### Core guidelines (`.trellis/spec/core/`)

| File | What it documents |
|------|------------------|
| `index.md` | Scope, AGENTS.md contracts to read first, pre-dev and completion checklists |
| `ffi-and-session.md` | `sc_*` export shapes, pointer and panic rules, handle and Arc rules, event buffering |
| `errors-and-events.md` | Error-code constants and segments, event envelope, the no-logging rule |
| `testing.md` | Where tests live, Chinese test names, in-process test servers |

### macOS guidelines (`.trellis/spec/macos/`)

| File | What it documents |
|------|------------------|
| `index.md` | Scope, topic index, build and acceptance checklist |
| `directory-structure.md` | Directory responsibilities and placement rules under `app/` |
| `c-abi-bridge.md` | `scCheck`, nonisolated bridge methods, subscription backlogs, config encoding |
| `swiftui-and-state.md` | Store shape and injection, shared controls, floating layers and zIndex table |
| `l10n-and-theme.md` | Two-dictionary L10n, palette-only colors, tokens aligned with Windows |
| `storage.md` | GRDB table and column additions, settings and secrets, resources, NSLog |

### Windows guidelines (`.trellis/spec/windows/`)

| File | What it documents |
|------|------------------|
| `index.md` | Scope, topic index, build and cross-platform sync checklist |
| `directory-structure.md` | Frontend and host file responsibilities, placement rules |
| `tauri-host.md` | Thin command wrappers, async plus spawn_blocking, events, file log, capabilities |
| `persistence-and-types.md` | JSON data files, serde defaults and explicit renames, `types.ts` mirror |
| `react-ui.md` | Tuple dictionary and `useT`, event routing, state ownership, style class prefixes |

### Thinking guides

`.trellis/spec/guides/` was rewritten for this project: a macOS-to-Windows
counterpart table (`code-reuse-thinking-guide.md`) and a contract-change flow
(`cross-layer-thinking-guide.md`). The generic Trellis template content,
including sections about Trellis's own source tree, was removed.

All spec files are written in Chinese, use English kebab-case file names, and
are limited to 80 lines each (tables over prose). Conventions already stated in
the repository root `AGENTS.md` are referenced by section or contract number,
not restated.

---

## How to fill the spec

### Step 1: Import from existing convention files first (preferred)

Search the repo for existing convention docs. If any exist, read them and
extract the relevant rules into the matching `.trellis/spec/` files —
usually much faster than documenting from scratch.

| File / Directory | Tool |
|------|------|
| `CLAUDE.md` / `CLAUDE.local.md` | Claude Code |
| `AGENTS.md` | Codex / Claude Code / agent-compatible tools |
| `.cursorrules` | Cursor |
| `.cursor/rules/*.mdc` | Cursor (rules directory) |
| `.windsurfrules` | Windsurf |
| `.clinerules` | Cline |
| `.roomodes` | Roo Code |
| `.github/copilot-instructions.md` | GitHub Copilot |
| `.vscode/settings.json` → `github.copilot.chat.codeGeneration.instructions` | VS Code Copilot |
| `CONVENTIONS.md` / `.aider.conf.yml` | aider |
| `CONTRIBUTING.md` | General project conventions |
| `.editorconfig` | Editor formatting rules |

### Step 2: Analyze the codebase for anything not covered by existing docs

Scan real code to discover patterns. Before writing each spec file:
- Find 2-3 real examples of each pattern in the codebase.
- Reference real file paths (not hypothetical ones).
- Document anti-patterns the team clearly avoids.

### Step 3: Document reality, not ideals

**Critical**: write what the code *actually does*, not what it should do.
Sub-agents match the spec, so aspirational patterns that don't exist in the
codebase will cause sub-agents to write code that looks out of place.

If the team has known tech debt, document the current state — improvement
is a separate conversation, not a bootstrap concern.

---

## Quick explainer of the runtime (share when they ask "why do we need spec at all")

- Every AI coding task spawns two sub-agents: `trellis-implement` (writes
  code) and `trellis-check` (verifies quality).
- Each task has `implement.jsonl` / `check.jsonl` manifests listing which
  spec files to load.
- The platform hook auto-injects those spec files + the task's `prd.md`
  into every sub-agent prompt, so the sub-agent codes/reviews per team
  conventions without anyone pasting them manually.
- Source of truth: `.trellis/spec/`. That's why filling it well now pays
  off forever.

---

## Completion

When the developer confirms the checklist items above are done with real
examples (not placeholders), guide them to run:

```bash
python3 ./.trellis/scripts/task.py finish
python3 ./.trellis/scripts/task.py archive 00-bootstrap-guidelines
```

After archive, every new developer who joins this project will get a
`00-join-<slug>` onboarding task instead of this bootstrap task.

---

## Suggested opening line

"Welcome to Trellis! Your init just set me up to help you fill the project
spec — a one-time setup so every future AI session follows the team's
conventions instead of writing generic code. Before we start, do you have
any existing convention docs (CLAUDE.md, .cursorrules, CONTRIBUTING.md,
etc.) I can pull from, or should I scan the codebase from scratch?"
