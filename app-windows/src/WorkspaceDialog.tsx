import { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { useT } from "./L10n";
import { captureWorkspace } from "./Workspace";
import type { Bookmark, Tab, Workspace } from "./types";

type Props = {
  tabs: Tab[];
  activeId: string | null;
  onOpen: (item: Workspace, current: Bookmark[]) => void;
  onClose: () => void;
};

type Change = { action: "save" | "replace" | "remove"; item: Workspace };

export default function WorkspaceDialog({ tabs, activeId, onOpen, onClose }: Props) {
  const t = useT();
  const dialog = useRef<HTMLDialogElement>(null);
  const locked = useRef(false);
  const [busy, setBusy] = useState(false);
  const [items, setItems] = useState<Workspace[] | null>(null);
  const [name, setName] = useState("");
  const [confirmation, setConfirmation] = useState<Change | null>(null);
  const [failed, setFailed] = useState(false);
  const canSave = !busy && !!items && !!name.trim() && tabs.length > 0 && tabs.length <= 64;

  useEffect(() => {
    const panel = dialog.current!;
    panel.showModal();
    let disposed = false;
    void invoke<Workspace[]>("list_workspaces").then(list => {
      if (!disposed) setItems(list);
    }).catch(() => { if (!disposed) setFailed(true); });
    return () => { disposed = true; panel.close(); };
  }, []);

  function dismiss() {
    if (locked.current) return;
    if (confirmation) setConfirmation(null);
    else onClose();
  }

  async function run(operation: () => Promise<void>) {
    if (locked.current) return;
    locked.current = true;
    setBusy(true);
    setFailed(false);
    try { await operation(); }
    catch { setFailed(true); }
    finally { locked.current = false; setBusy(false); }
  }

  function commit({ action, item }: Change) {
    void run(async () => {
      const list = action === "remove"
        ? await invoke<Workspace[]>("delete_workspace", { name: item.name })
        : await invoke<Workspace[]>("save_workspace", { item, overwrite: action === "replace" });
      setItems(list);
      setConfirmation(null);
      if (action !== "remove") setName("");
    });
  }

  function save() {
    if (!canSave || confirmation) return;
    const item = captureWorkspace(name, tabs, activeId);
    if (items?.some(entry => entry.name === item.name)) setConfirmation({ action: "replace", item });
    else commit({ action: "save", item });
  }

  return (
    <dialog ref={dialog} className="modal workspace-dialog" aria-labelledby="workspace-title"
      onCancel={event => { event.preventDefault(); dismiss(); }}>
      <h2 id="workspace-title">{t("workspace.title")}</h2>
      {confirmation ? <>
        <div>{t(confirmation.action === "remove" ? "workspace.remove" : "workspace.replace", confirmation.item.name)}</div>
        <div className="modal-actions">
          <button disabled={busy} onClick={dismiss}>{t("common.cancel")}</button>
          <button disabled={busy} className="danger" onClick={() => commit(confirmation)}>
            {t(confirmation.action === "remove" ? "common.delete" : "workspace.overwrite")}
          </button>
        </div>
      </> : <>
        <div className="workspace-row">
          <input autoFocus value={name} aria-label={t("workspace.name")} placeholder={t("workspace.name")}
            disabled={busy} onChange={event => setName(event.target.value)} />
          <button className="primary" disabled={!canSave} onClick={save}>{t("common.save")}</button>
        </div>
        <span>{t("workspace.hint")}</span>
        {tabs.length > 64 && <div role="alert">{t("workspace.limit")}</div>}
        {items?.length === 0 && <span>{t("workspace.empty")}</span>}
        <div className="workspace-list">
          {items?.map(item => (
            <div key={item.name} className="workspace-row">
              <strong title={item.name}>{item.name}</strong>
              <span>{t("workspace.tabs", item.tabs.length)}</span>
              <button disabled={busy} onClick={() => void run(async () => {
                const current = await invoke<Bookmark[]>("list_bookmarks");
                onOpen(item, current);
              })}>{t("workspace.open")}</button>
              <button disabled={busy} className="danger" onClick={() => setConfirmation({ action: "remove", item })}>
                {t("common.delete")}
              </button>
            </div>
          ))}
        </div>
        <div className="modal-actions"><button disabled={busy} onClick={dismiss}>{t("common.close")}</button></div>
      </>}
      {failed && <div role="alert">{t("workspace.error")}</div>}
    </dialog>
  );
}
