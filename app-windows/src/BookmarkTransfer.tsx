import { invoke } from "@tauri-apps/api/core";
import { open as openDialog, save as saveDialog } from "@tauri-apps/plugin-dialog";
import { useState } from "react";
import { useT } from "./L10n";
import type { ExportOutcome, ImportOutcome } from "./types";

type Props = {
  onClose: () => void;
  onImported: () => void;
  onToast: (kind: "ok" | "err", text: string) => void;
};

/// 导出书签：口令 ×2，后台加密后写入 SQEXPORT 文件（与 macOS 格式一致）
export function ExportDialog({ onClose, onToast }: Props) {
  const t = useT();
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
      title: t("bookmark.export.title"),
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
          ? t("bookmark.export.doneSkip", result.undecryptable)
          : t("bookmark.export.done"),
      );
      onClose();
    } catch (error) {
      onToast("err", String(error));
    } finally {
      setWorking(false);
    }
  }

  return (
    <Modal title={t("bookmark.export.title")} onDismiss={onClose} width={380}>
      <p className="dialog-text">{t("bookmark.export.hint")}</p>
      <label className="dialog-field">
        <span>{t("bookmark.passphrase")}</span>
        <input
          type="password"
          autoFocus
          value={pass1}
          onChange={(event) => setPass1(event.target.value)}
        />
      </label>
      <label className="dialog-field">
        <span>{t("bookmark.passphraseConfirm")}</span>
        <input
          type="password"
          value={pass2}
          onChange={(event) => setPass2(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter") void runExport();
          }}
        />
      </label>
      {mismatch && <div className="dialog-error">{t("bookmark.passphraseMismatch")}</div>}
      {working && <div className="dialog-hint">{t("bookmark.encrypting")}</div>}
      <div className="dialog-actions">
        <button onClick={onClose}>{t("common.cancel")}</button>
        <button className="primary" disabled={working} onClick={() => void runExport()}>
          {t("bookmark.export.button")}
        </button>
      </div>
    </Modal>
  );
}

/// 导入书签：选文件 → 输口令 → 合并（口令错误可重试）
export function ImportDialog({ onClose, onImported, onToast }: Props) {
  const t = useT();
  const [filePath, setFilePath] = useState("");
  const [pass, setPass] = useState("");
  const [working, setWorking] = useState(false);
  const [error, setError] = useState("");

  async function pickFile() {
    const picked = await openDialog({
      multiple: false,
      title: t("bookmark.pickFile"),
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
        t(
          "bookmark.import.done",
          outcome.added,
          outcome.updated,
          outcome.droppedHops > 0 ? t("bookmark.import.dropHops", outcome.droppedHops) : "",
        ),
      );
      onImported();
      onClose();
    } catch (raw) {
      const text = String(raw);
      setError(text.includes("7003") ? t("bookmark.import.wrongPass") : text);
    } finally {
      setWorking(false);
    }
  }

  return (
    <Modal title={t("bookmark.import.title")} onDismiss={onClose} width={400}>
      <p className="dialog-text">{t("bookmark.import.hint")}</p>
      <div className="dialog-field">
        <span>{t("bookmark.import.file")}</span>
        <div className="field-inline">
          <input readOnly value={filePath} placeholder={t("bookmark.import.noFile")} />
          <button onClick={() => void pickFile()}>{t("bookmark.import.choose")}</button>
        </div>
      </div>
      <label className="dialog-field">
        <span>{t("bookmark.passphrase")}</span>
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
      {working && <div className="dialog-hint">{t("bookmark.import.working")}</div>}
      <div className="dialog-actions">
        <button onClick={onClose}>{t("common.cancel")}</button>
        <button
          className="primary"
          disabled={working || !filePath}
          onClick={() => void runImport()}
        >
          {t("bookmark.import.button")}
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
