import { invoke } from "@tauri-apps/api/core";
import { useEffect, useMemo, useRef, useState } from "react";
import { useT } from "./L10n";
import type { QuickCommand, QuickCommandFolder, QuickData } from "./types";
import SquallDropdown, { type DropdownOption } from "./SquallDropdown";


/// 弹窗 Esc 关闭（capture 截断，避免按键继续传给终端）；语义对齐 macOS SquallModal onDismiss
function useEscClose(onClose: () => void) {
  const closeRef = useRef(onClose);
  closeRef.current = onClose;
  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      event.preventDefault();
      event.stopPropagation();
      closeRef.current();
    }
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, []);
}
// 快速命令侧栏在终端右侧停靠，展开时占用 300 像素。

const LEGACY_KEY = "quickCommands";
const EXPANDED_KEY = "quickCmdExpandedFolders";

/// 文件夹展开态记忆（本机 UI 轻状态，不进 Rust 存储；对齐 macOS UserDefaults 键）
export function loadExpandedFolders(): Set<string> {
  try {
    const raw = localStorage.getItem(EXPANDED_KEY);
    const list = raw ? (JSON.parse(raw) as string[]) : [];
    return new Set(Array.isArray(list) ? list : []);
  } catch {
    return new Set();
  }
}

export function saveExpandedFolders(ids: Set<string>) {
  try {
    localStorage.setItem(EXPANDED_KEY, JSON.stringify([...ids]));
  } catch {
    // 忽略存储失败（展开态仅影响观感）
  }
}

/// 旧 localStorage 快速命令一次性迁移到 Rust 存储：
/// 逐条保存（folderId=null、appendNL=true），全部成功才清旧键；异常保留旧键下次重试
export async function migrateLegacyQuickCommands(): Promise<boolean> {
  let raw: string | null = null;
  try {
    raw = localStorage.getItem(LEGACY_KEY);
  } catch {
    return false;
  }
  if (!raw) return false;
  try {
    const legacy = JSON.parse(raw) as { id?: string; name?: string; command?: string }[];
    if (!Array.isArray(legacy) || legacy.length === 0) {
      localStorage.removeItem(LEGACY_KEY);
      return false;
    }
    for (const item of legacy) {
      const name = (item.name ?? "").trim();
      const command = (item.command ?? "").trim();
      if (!name) continue;
      await invoke("save_quick_command", {
        item: {
          id: typeof item.id === "string" ? item.id : "",
          name,
          command,
          folderId: null,
          appendNL: true,
        },
      });
    }
    localStorage.removeItem(LEGACY_KEY);
    return true;
  } catch {
    // 任何一步失败：保留旧键，下次启动重试
    return false;
  }
}


type SidebarProps = {
  data: QuickData;
  /// 范围：true = 广播，false = 当前窗格（由 App 绑定活动标签后下发）
  broadcast: boolean;
  /// 当前所示目标签名：按下发送区时暂存，click 时交 App 与最新状态比较
  targetKey: string;
  /// 当前范围可发送目标数量（广播时显示计数；与禁用、点击校验共用同一规则）
  targetCount: number;
  /// 当前范围无可用目标时禁用发送区；管理操作不受影响
  sendDisabled: boolean;
  expanded: Set<string>;
  onToggleFolder: (id: string) => void;
  /// 发送（appendNL = 行内勾选：发送后只追加一次回车；pressedKey = 按下时所示目标）
  onSend: (text: string, appendNL: boolean, pressedKey: string) => void;
  /// 显式设置范围（重复选择幂等，不翻转）
  onSetBroadcast: (broadcast: boolean) => void;
  onClose: () => void;
  onEditCommand: (command: QuickCommand | null, presetFolderId: string | null) => void;
  onEditFolder: (folder: QuickCommandFolder | null) => void;
  onDeleteFolder: (folder: QuickCommandFolder) => void;
  onUpdateCommand: (command: QuickCommand) => void;
  onDeleteCommand: (command: QuickCommand) => void;
};

/// 右停靠全高列：头部（标题/关闭、范围选择、广播计数）+ 工具行（搜索/新增）+ 列表（文件夹 + 命令行两行式）。
/// 布局语义：由外层 flex 行挤压终端让位（不进分屏布局树，契约 21 零改动），内容零遮挡。
export default function QuickCommandSidebar({
  data,
  broadcast,
  targetKey,
  targetCount,
  sendDisabled,
  expanded,
  onToggleFolder,
  onSend,
  onSetBroadcast,
  onClose,
  onEditCommand,
  onEditFolder,
  onDeleteFolder,
  onUpdateCommand,
  onDeleteCommand,
}: SidebarProps) {
  const t = useT();
  const [search, setSearch] = useState("");
  /// 按下发送区时所示的目标签名：覆盖按下到 click 之间会话变化（含同数替换）
  const pressedTargetKeyRef = useRef<string | null>(null);
  const keyword = search.trim().toLowerCase();
  const searching = keyword !== "";
  // 搜索命中：名称 + 命令内容 contains；过滤态拍平，不分文件夹
  const matched = useMemo(
    () =>
      data.commands.filter(
        (item) =>
          item.name.toLowerCase().includes(keyword) || item.command.toLowerCase().includes(keyword),
      ),
    [data.commands, keyword],
  );
  const commandsIn = (folderId: string) => data.commands.filter((item) => item.folderId === folderId);
  const rootCommands = data.commands.filter((item) => item.folderId === null);
  const isEmpty = data.commands.length === 0 && data.folders.length === 0;

  const sendHint = sendDisabled
    ? t("quickcmd.noTarget")
    : broadcast ? t("quickcmd.broadcastCount", targetCount) : t("quickcmd.sendHint");
  function commandRow(item: QuickCommand, child: boolean) {
    return (
      <div className={`qcmd-row ${child ? "child" : ""}`} key={item.id}>
        {/* 三个平级按钮：发送区 / 回车勾选框 / 操作组；行容器不挂点击（1.3.0 R2） */}
        <button
          className="qcmd-send"
          title={sendHint}
          disabled={sendDisabled}
          onPointerDown={() => {
            pressedTargetKeyRef.current = targetKey;
          }}
          onPointerCancel={() => {
            pressedTargetKeyRef.current = null;
          }}
          onKeyDown={(event) => {
            if (event.key !== "Enter" && event.key !== " ") return;
            // 长按空格时保留首次按下的目标，长按回车时阻止重复激活。
            if (event.repeat) {
              event.preventDefault();
              return;
            }
            pressedTargetKeyRef.current = targetKey;
          }}
          onClick={() => {
            const pressedKey = pressedTargetKeyRef.current ?? targetKey;
            pressedTargetKeyRef.current = null;
            onSend(item.command, item.appendNL, pressedKey);
          }}
        >
          <span className="qcmd-name">{item.name}</span>
          <span className="qcmd-text">{item.command}</span>
        </button>
        <button
          className={`qcmd-nl ${item.appendNL ? "on" : ""}`}
          title={t("quickcmd.appendNL")}
          aria-label={t("quickcmd.appendNL")}
          aria-pressed={item.appendNL}
          onClick={() => onUpdateCommand({ ...item, appendNL: !item.appendNL })}
        >
          <span className="qcmd-nl-box">{item.appendNL ? "✓" : ""}</span>
          <span className="qcmd-nl-label">{t("quickcmd.enter")}</span>
        </button>
        <div className="qcmd-row-ops">
          <button title={t("quickcmd.edit")} onClick={() => onEditCommand(item, null)}>
            {t("quickcmd.edit")}
          </button>
          <button className="danger" title={t("common.delete")} onClick={() => onDeleteCommand(item)}>
            {t("common.delete")}
          </button>
        </div>
      </div>
    );
  }

  return (
    <aside className="qcmd-sidebar">
      <div className="qcmd-head">
        <div className="qcmd-head-top">
          <span className="qcmd-title">{t("quickcmd.title")}</span>
          <span className="qcmd-spacer" />
          <button
            className="qcmd-close"
            onClick={onClose}
            aria-label={t("common.close")}
            title={t("common.close")}
          >
            ×
          </button>
        </div>
        {/* 范围显式选择：当前窗格 / 广播；重复选择幂等，仅切换范围不发送 */}
        <div className="qcmd-scope" role="group" aria-label={t("quickcmd.scopeLabel")}>
          <button
            className={`qcmd-scope-btn ${!broadcast ? "active" : ""}`}
            aria-pressed={!broadcast}
            onClick={() => onSetBroadcast(false)}
          >
            {t("quickcmd.scope.current")}
          </button>
          <button
            className={`qcmd-scope-btn ${broadcast ? "active" : ""}`}
            aria-pressed={broadcast}
            onClick={() => onSetBroadcast(true)}
          >
            {t("quickcmd.scope.broadcast")}
          </button>
        </div>
        {broadcast && (
          <div className={`qcmd-target ${targetCount === 0 ? "alert" : ""}`}>
            {t("quickcmd.broadcastCount", targetCount)}
          </div>
        )}
      </div>

      <div className="qcmd-tools">
        <input
          className="qcmd-search"
          value={search}
          onChange={(event) => setSearch(event.target.value)}
          placeholder={t("search.placeholder")}
        />
        <button className="qcmd-tool" onClick={() => onEditCommand(null, null)}>
          + {t("quickcmd.add")}
        </button>
        <button className="qcmd-tool" onClick={() => onEditFolder(null)}>
          + {t("quickcmd.addFolder")}
        </button>
      </div>

      <div className="qcmd-list">
        {searching ? (
          <>
            {matched.map((item) => commandRow(item, false))}
            {matched.length === 0 && <div className="qcmd-empty">{t("quickcmd.noMatch")}</div>}
          </>
        ) : isEmpty ? (
          <div className="qcmd-empty">{t("quickcmd.emptyHint")}</div>
        ) : (
          <>
            {data.folders.map((folder) => {
              const children = commandsIn(folder.id);
              const open = expanded.has(folder.id);
              return (
                <div className="qcmd-folder-group" key={folder.id}>
                  <div className="qcmd-folder">
                    {/* 折叠区与操作组互为平级按钮（同命令行处理，避免父子手势竞争） */}
                    <button className="qcmd-folder-toggle" onClick={() => onToggleFolder(folder.id)}>
                      <span className="qcmd-chev">{open ? "▾" : "▸"}</span>
                      <span className="qcmd-folder-name">{folder.name}</span>
                      <span className="qcmd-folder-count">{children.length}</span>
                    </button>
                    <div className="qcmd-row-ops">
                      <button
                        title={t("quickcmd.add")}
                        onClick={() => onEditCommand(null, folder.id)}
                      >
                        +
                      </button>
                      <button title={t("quickcmd.rename")} onClick={() => onEditFolder(folder)}>
                        {t("quickcmd.rename")}
                      </button>
                      <button
                        className="danger"
                        title={t("common.delete")}
                        onClick={() => onDeleteFolder(folder)}
                      >
                        {t("common.delete")}
                      </button>
                    </div>
                  </div>
                  {/* 子命令块：左侧 1px 竖线由 .qcmd-children::before 绘制（对齐文件夹箭头中心） */}
                  {open && children.length > 0 && (
                    <div className="qcmd-children">
                      {children.map((item) => commandRow(item, true))}
                    </div>
                  )}
                </div>
              );
            })}
            {rootCommands.map((item) => commandRow(item, false))}
          </>
        )}
      </div>
    </aside>
  );
}

// MARK: - 文件夹下拉选项（同名消歧，对齐 macOS QuickFolderLabels.make）

/// 根级 + 全部文件夹；同名第 2 个起追加「 (N)」，N 为该名字的出现序号（含第 1 次）。
/// 例：测试、运维、测试 → 根级、测试、运维、测试 (2)。
export function folderDropdownOptions(
  folders: QuickCommandFolder[],
  rootLabel: string,
): DropdownOption[] {
  const options: DropdownOption[] = [{ value: "", label: rootLabel }];
  const seen: Record<string, number> = {};
  for (const folder of folders) {
    const count = (seen[folder.name] ?? 0) + 1;
    seen[folder.name] = count;
    options.push({
      value: folder.id,
      label: count === 1 ? folder.name : `${folder.name} (${count})`,
    });
  }
  return options;
}

// MARK: - 命令编辑弹窗内容（新建/编辑）

type CommandEditorProps = {
  /// nil = 新建；非 nil = 编辑
  editing: QuickCommand | null;
  /// 新建时的预置文件夹（编辑态忽略）
  presetFolderId: string | null;
  folders: QuickCommandFolder[];
  onCancel: () => void;
  onSave: (name: string, command: string, folderId: string | null, appendNL: boolean) => void;
};

export function CommandEditorDialog({
  editing,
  presetFolderId,
  folders,
  onCancel,
  onSave,
}: CommandEditorProps) {
  const t = useT();
  const [name, setName] = useState(editing?.name ?? "");
  const [command, setCommand] = useState(editing?.command ?? "");
  const [folderId, setFolderId] = useState<string | null>(editing ? editing.folderId : presetFolderId);
  const [appendNL, setAppendNL] = useState(editing ? editing.appendNL : true);
  const valid = name.trim() !== "" && command.trim() !== "";
  useEscClose(onCancel);

  return (
    <div className="modal-backdrop qcmd-dialog-backdrop" onClick={onCancel}>
      <div
        className="modal qcmd-dialog"
        role="dialog"
        aria-modal="true"
        onClick={(event) => event.stopPropagation()}
      >
        <h2>{editing ? t("quickcmd.editCmdTitle") : t("quickcmd.newCmdTitle")}</h2>
        {/* 三个输入用 placeholder（对齐 macOS SquallTextField），不使用常驻可见 label */}
        <input
          className="qcmd-field"
          autoFocus
          value={name}
          placeholder={t("quickcmd.nameHint")}
          aria-label={t("quickcmd.nameHint")}
          onChange={(event) => setName(event.target.value)}
        />
        <input
          className="qcmd-field"
          value={command}
          placeholder={t("quickcmd.cmdHint")}
          aria-label={t("quickcmd.cmdHint")}
          onChange={(event) => setCommand(event.target.value)}
        />
        <SquallDropdown
          value={folderId ?? ""}
          options={folderDropdownOptions(folders, t("quickcmd.root"))}
          ariaLabel={t("quickcmd.folderHint")}
          onChange={(next) => setFolderId(next === "" ? null : next)}
        />
        <label className="qcmd-check">
          <input
            type="checkbox"
            checked={appendNL}
            onChange={(event) => setAppendNL(event.target.checked)}
          />
          {t("quickcmd.appendNL")}
        </label>
        <div className="modal-actions">
          <button onClick={onCancel}>{t("common.cancel")}</button>
          <button
            className="primary"
            disabled={!valid}
            onClick={() =>
              onSave(
                name.trim(),
                command.trim(),
                // 编辑期间所属文件夹可能已被删除：不命中则落根级（对齐 macOS 容错）
                folders.some((folder) => folder.id === folderId) ? folderId : null,
                appendNL,
              )
            }
          >
            {t("common.save")}
          </button>
        </div>
      </div>
    </div>
  );
}

// MARK: - 文件夹命名弹窗内容（新建/重命名）

export function FolderEditorDialog({
  folder,
  onCancel,
  onSave,
}: {
  folder: QuickCommandFolder | null;
  onCancel: () => void;
  onSave: (name: string) => void;
}) {
  const t = useT();
  const [name, setName] = useState(folder?.name ?? "");
  useEscClose(onCancel);
  return (
    <div className="modal-backdrop qcmd-dialog-backdrop" onClick={onCancel}>
      <div
        className="modal qcmd-dialog qcmd-dialog-narrow"
        role="dialog"
        aria-modal="true"
        onClick={(event) => event.stopPropagation()}
      >
        <h2>{folder ? t("quickcmd.renameFolder") : t("quickcmd.addFolder")}</h2>
        <input
          className="qcmd-field"
          autoFocus
          value={name}
          placeholder={t("quickcmd.folderNameHint")}
          aria-label={t("quickcmd.folderNameHint")}
          onChange={(event) => setName(event.target.value)}
        />
        <div className="modal-actions">
          <button onClick={onCancel}>{t("common.cancel")}</button>
          <button className="primary" disabled={name.trim() === ""} onClick={() => onSave(name.trim())}>
            {t("common.save")}
          </button>
        </div>
      </div>
    </div>
  );
}

// MARK: - 删除文件夹确认（子命令回根级，不级联删）

export function DeleteFolderDialog({
  folder,
  onCancel,
  onConfirm,
}: {
  folder: QuickCommandFolder;
  onCancel: () => void;
  onConfirm: () => void;
}) {
  const t = useT();
  useEscClose(onCancel);
  return (
    <div className="modal-backdrop qcmd-dialog-backdrop" onClick={onCancel}>
      <div
        className="modal qcmd-dialog"
        role="dialog"
        aria-modal="true"
        onClick={(event) => event.stopPropagation()}
      >
        <h2>{t("quickcmd.delFolderTitle")}</h2>
        <p className="split-confirm-text">{t("quickcmd.delFolderDesc", folder.name)}</p>
        <div className="modal-actions">
          <button onClick={onCancel}>{t("common.cancel")}</button>
          <button className="danger" onClick={onConfirm}>
            {t("common.delete")}
          </button>
        </div>
      </div>
    </div>
  );
}

// MARK: - 广播输入（任意文本发到当前 tab 全窗格；发送端预拼回车）

export function BroadcastSheet({
  paneCount,
  onSend,
  onClose,
}: {
  paneCount: number;
  onSend: (text: string) => void;
  onClose: () => void;
}) {
  const t = useT();
  const [text, setText] = useState("");
  /// 打开弹窗前持有焦点的元素（从右键菜单进入时是终端的 textarea）：输入框随弹窗卸载后
  /// 焦点会落到 body，终端光标变空心、无法继续键入，所以关闭时把焦点还给它
  const [opener] = useState(
    () => (document.activeElement instanceof HTMLElement ? document.activeElement : null),
  );
  useEffect(() => {
    return () => {
      if (opener && opener.isConnected && opener !== document.body) {
        opener.focus({ preventScroll: true });
      }
    };
  }, [opener]);
  useEscClose(onClose);
  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div
        className="modal broadcast-sheet"
        role="dialog"
        aria-modal="true"
        onClick={(event) => event.stopPropagation()}
      >
        <h2>{t("broadcast.title")}</h2>
        <p className="split-confirm-text">{t("broadcast.desc", paneCount)}</p>
        <input
          className="qcmd-field"
          autoFocus
          value={text}
          placeholder={t("broadcast.hint")}
          aria-label={t("broadcast.hint")}
          onChange={(event) => setText(event.target.value)}
        />
        <div className="modal-actions">
          <button onClick={onClose}>{t("common.cancel")}</button>
          <button
            className="primary"
            disabled={text === ""}
            onClick={() => {
              if (text === "") return;
              onSend(text);
              onClose();
            }}
          >
            {t("broadcast.send")}
          </button>
        </div>
      </div>
    </div>
  );
}
