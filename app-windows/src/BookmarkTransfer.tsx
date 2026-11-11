import { invoke } from "@tauri-apps/api/core";
import { open as openDialog, save as saveDialog } from "@tauri-apps/plugin-dialog";
import { useState } from "react";
import type { ExportOutcome, ImportOutcome } from "./types";

type Props = {
  onClose: () => void;
  onImported: () => void;
  onToast: (kind: "ok" | "err", text: string) => void;
};

/// 导出书签：口令 ×2，后台加密后写入 SQEXPORT 文件（与 macOS 格式一致）
export function ExportDialog({ onClose, onToast }: Props) {
  const [pass1, setPass1] = useState("");
  const [pass2, setPass2] = useState("");
  const [mismatch, setMismatch] = useState(false);
  const [working, setWorking] = useState(false);

  async function runExport() {
    if (working) return;
    setMismatch(false);
    if (!pass1 || pass1 !== pass2) {
      setMismatch(true);
      return;
    }
    const target = await saveDialog({
      defaultPath: "squall-bookmarks.sqlexport",
      title: "导出书签",
    });
    if (!target) return;
    setWorking(true);
    try {
      const result = await invoke<ExportOutcome>("export_bookmarks", {
        passphrase: pass1,
      });
      await invoke("local_write_bytes", { path: target, data: result.file });
      onToast(
        "ok",
        result.undecryptable > 0
          ? `导出完成，${result.undecryptable} 条凭据本机无法解开，已留空`
          : "导出完成",
      );
      onClose();
    } catch (error) {
      onToast("err", String(error));
    } finally {
      setWorking(false);
    }
  }

  return (
    <Modal title="导出书签" onDismiss={onClose} width={380}>
      <p className="dialog-text">导出文件使用口令加密，可导入到另一台电脑。</p>
      <label className="dialog-field">
        <span>口令</span>
        <input
          type="password"
          autoFocus
          value={pass1}
          onChange={(event) => setPass1(event.target.value)}
        />
      </label>
      <label className="dialog-field">
        <span>确认口令</span>
        <input
          type="password"
          value={pass2}
          onChange={(event) => setPass2(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter") void runExport();
          }}
        />
      </label>
      {mismatch && <div className="dialog-error">两次输入的口令不一致</div>}
      {working && <div className="dialog-hint">正在加密…</div>}
      <div className="dialog-actions">
        <button onClick={onClose}>取消</button>
        <button className="primary" disabled={working} onClick={() => void runExport()}>
          导出
        </button>
      </div>
    </Modal>
  );
}

/// 导入书签：选文件 → 输口令 → 合并（口令错误可重试）
export function ImportDialog({ onClose, onImported, onToast }: Props) {
  const [filePath, setFilePath] = useState("");
  const [pass, setPass] = useState("");
  const [working, setWorking] = useState(false);
  const [error, setError] = useState("");

  async function pickFile() {
    const picked = await openDialog({
      multiple: false,
      title: "选择书签导出文件",
    });
    if (typeof picked === "string") {
      setFilePath(picked);
      setError("");
    }
  }

  async function runImport() {
    if (working || !filePath) return;
    setWorking(true);
    setError("");
    try {
      const data = await invoke<number[]>("local_read_bytes", { path: filePath });
      const outcome = await invoke<ImportOutcome>("import_bookmarks", {
        passphrase: pass,
        data,
      });
      onToast(
        "ok",
        `导入完成：新增 ${outcome.added}，更新 ${outcome.updated}${
          outcome.droppedHops > 0 ? `，丢弃失效跳板 ${outcome.droppedHops}` : ""
        }`,
      );
      onImported();
      onClose();
    } catch (raw) {
      const text = String(raw);
      setError(text.includes("7003") ? "口令错误，请重新输入" : text);
    } finally {
      setWorking(false);
    }
  }

  return (
    <Modal title="导入书签" onDismiss={onClose} width={400}>
      <p className="dialog-text">选择由 Squall 导出的书签文件，输入导出时设置的口令。</p>
      <div className="dialog-field">
        <span>文件</span>
        <div className="field-inline">
          <input readOnly value={filePath} placeholder="尚未选择" />
          <button onClick={() => void pickFile()}>选择…</button>
        </div>
      </div>
      <label className="dialog-field">
        <span>口令</span>
        <input
          type="password"
          disabled={!filePath}
          value={pass}
          onChange={(event) => setPass(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter") void runImport();
          }}
        />
      </label>
      {error && <div className="dialog-error">{error}</div>}
      {working && <div className="dialog-hint">正在解密并合并…</div>}
      <div className="dialog-actions">
        <button onClick={onClose}>取消</button>
        <button
          className="primary"
          disabled={working || !filePath}
          onClick={() => void runImport()}
        >
          导入
        </button>
      </div>
    </Modal>
  );
}

function Modal({
  title,
  width,
  onDismiss,
  children,
}: {
  title: string;
  width: number;
  onDismiss: () => void;
  children: React.ReactNode;
}) {
  return (
    <div className="modal-backdrop" onClick={onDismiss}>
      <div
        className="modal dialog"
        style={{ width }}
        onClick={(event) => event.stopPropagation()}
      >
        <h2>{title}</h2>
        {children}
      </div>
    </div>
  );
}
