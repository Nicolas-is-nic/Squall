import { invoke } from "@tauri-apps/api/core";

/// 外部编辑器登记表（窗口级单例）：跨 SftpPanel 重挂保留，进程退出即清空。
/// 弹窗续体也放在这里：面板卸载（关 SFTP 视图、切分屏焦点）不得决议，
/// 否则用户未做的选择会被静默当成「放弃」，暂存副本随之丢失。

export type EditEntry = {
  key: string;
  sessionId: number;
  /// 远端绝对路径（登记表主键的一部分）
  remotePath: string;
  /// 本地暂存副本的绝对路径
  staging: string;
  /// 下载前 stat 的基线（回传冲突判定用，不得取列表值）
  baseSize: number;
  baseMtime: number;
  /// 最近一次观测到的暂存文件尺寸/修改时间/内容摘要（变更检测用）
  lastSize: number;
  lastMtime: number;
  /// 内容摘要：同长度同 mtime 的改写也必须判定为已变更
  lastDigest: string;
  dirty: boolean;
  uploading: boolean;
  /// 暂存下载在途（期间再次点「打开」只提示，不重复入队）
  downloading: boolean;
};

export type EditConflictDecision =
  | { type: "overwrite" }
  | { type: "saveAs" }
  | { type: "discard" }
  /// 会话结束/进程退出：只中止续体，不处理暂存文件（目录由清理逻辑删除）
  | { type: "abort" };

export type EditConflict = {
  key: string;
  sessionId: number;
  remotePath: string;
  name: string;
  resolve: (decision: EditConflictDecision) => void;
};

const entries = new Map<string, EditEntry>();
const conflicts = new Map<string, EditConflict>();
const listeners = new Set<() => void>();
let rootCache: string | null = null;

/// 登记主键按会话和原始远端路径区分，不做大小写折叠
/// （大小写不敏感卷上的路径冲突由 stagingPathFor 的精确路径桶隔离）
export function editKey(sessionId: number, remotePath: string): string {
  return `${sessionId}:${remotePath}`;
}

export function subscribeEdits(listener: () => void): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function notifyEdits(): void {
  for (const listener of listeners) listener();
}

export function getEdit(sessionId: number, remotePath: string): EditEntry | undefined {
  return entries.get(editKey(sessionId, remotePath));
}

export function listEdits(sessionId: number): EditEntry[] {
  return [...entries.values()].filter((entry) => entry.sessionId === sessionId);
}

export function putEdit(entry: EditEntry): void {
  entries.set(entry.key, entry);
  notifyEdits();
}

export function patchEdit(key: string, patch: Partial<EditEntry>): void {
  const current = entries.get(key);
  if (!current) return;
  entries.set(key, { ...current, ...patch });
  notifyEdits();
}

export function deleteEdit(key: string): void {
  entries.delete(key);
  notifyEdits();
}

export function addConflict(conflict: EditConflict): void {
  conflicts.set(conflict.key, conflict);
  notifyEdits();
}

export function listConflicts(sessionId: number): EditConflict[] {
  return [...conflicts.values()].filter((item) => item.sessionId === sessionId);
}

/// 决议并释放续体：调用方随后按 decision 执行覆盖/另存/回收站
export function settleConflict(key: string, decision: EditConflictDecision): void {
  const conflict = conflicts.get(key);
  if (!conflict) return;
  conflicts.delete(key);
  notifyEdits();
  conflict.resolve(decision);
}

/// 会话结束/退出：登记表清空，所有挂起续体按「中止」收尾（不动暂存目录）
export function clearEditSession(sessionId: number): void {
  for (const entry of [...entries.values()]) {
    if (entry.sessionId === sessionId) entries.delete(entry.key);
  }
  for (const conflict of [...conflicts.values()]) {
    if (conflict.sessionId !== sessionId) continue;
    conflicts.delete(conflict.key);
    conflict.resolve({ type: "abort" });
  }
  notifyEdits();
}

/// 暂存根目录（%LOCALAPPDATA%\Squall\editor-staging），首次调用向宿主索取
export async function stagingRoot(): Promise<string> {
  if (rootCache) return rootCache;
  const root = await invoke<string>("editor_staging_root");
  rootCache = root;
  return root;
}

/// 段名 djb2 短哈希：截断长段时保唯一（a 与 a-前 111 字符相同的长名不碰撞）
function hash8(text: string): string {
  let h = 5381;
  for (let i = 0; i < text.length; i += 1) {
    h = ((h << 5) + h + text.charCodeAt(i)) >>> 0;
  }
  return h.toString(16).padStart(8, "0");
}

/// Windows 保留设备名（含带扩展名形态；加前缀 %7E 保住扩展名的编辑器关联）
const RESERVED_NAMES = /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)/i;
/// 段编码后允许的最大长度（为截断哈希留 9 字符）
const SEGMENT_MAX = 120;

/// 远端段名 → Windows 合法段名：百分号转义保证映射单射
/// （简单替换 `_` 会让 `a:b` 与 `a_b` 撞到同一暂存路径，回传时静默写错远端）
function encodeSegment(segment: string): string {
  if (segment === "..") return "%2E%2E";
  let out = "";
  for (const ch of segment) {
    const code = ch.codePointAt(0) ?? 0;
    if (code < 0x20 || /[<>:"|?*%\\]/u.test(ch)) {
      out += `%${code.toString(16).toUpperCase().padStart(2, "0")}`;
    } else {
      out += ch;
    }
  }
  // 段末尾的点/空格在 Windows 非法：编码保义
  out = out.replace(/[. ]+$/, (tail) =>
    [...tail]
      .map((c) => `%${c.charCodeAt(0).toString(16).toUpperCase().padStart(2, "0")}`)
      .join(""),
  );
  if (RESERVED_NAMES.test(out)) out = `%7E${out}`;
  if (out.length > SEGMENT_MAX) {
    // 截断长段时保留扩展名，并用完整原段哈希保唯一
    const suffix = `-${hash8(out)}`;
    const dot = out.lastIndexOf(".");
    const tail = dot > 0 && out.length - dot <= 24 ? out.slice(dot) : "";
    const head = out.slice(0, Math.max(1, SEGMENT_MAX - suffix.length - tail.length));
    out = `${head}${suffix}${tail}`;
  }
  return out || "%5F";
}

/// 64 位双散列路径指纹：仅大小写不同的原始远端路径必须得到不同桶名，
/// 避免在 Windows 等不区分大小写的卷上共用同一暂存文件。
function hashPath(text: string): string {
  let h1 = 0x811c9dc5;
  let h2 = 5381;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    h1 ^= code;
    h1 = Math.imul(h1, 0x01000193) >>> 0;
    h2 = ((h2 << 5) + h2 + code) >>> 0;
  }
  h1 ^= text.length;
  h1 = Math.imul(h1, 0x01000193) >>> 0;
  h2 ^= text.length;
  h2 = ((h2 << 5) + h2) >>> 0;
  return `${h1.toString(16).padStart(8, "0")}${h2.toString(16).padStart(8, "0")}`;
}

/// 远端绝对路径 → 暂存镜像路径：会话目录内先按原始路径分配精确桶目录，
/// 再逐段编码（保单射），保留层级、转义和扩展名。
export function stagingPathFor(root: string, sessionId: number, remotePath: string): string {
  const segments = remotePath
    .split("/")
    .filter((segment) => segment.length > 0 && segment !== ".")
    .map(encodeSegment);
  // 大小写不敏感卷上 `a.txt`/`A.txt`、`dir/x`/`DIR/x` 直接镜像会互相覆盖；
  // 桶目录只依赖原始远端路径的精确字节，同路径重复打开仍复用同一位置。
  const bucket = `p-${hashPath(remotePath)}`;
  return [root, String(sessionId), bucket, ...segments].join("\\");
}

/// 会话结束删暂存目录：整目录删除（草稿不可恢复，与 Mac 一致）
export async function removeSessionStaging(sessionId: number): Promise<void> {
  try {
    const root = await stagingRoot();
    await invoke("local_remove", { path: `${root}\\${sessionId}`, isDir: true });
  } catch {
    // 目录不存在或宿主不可用：忽略
  }
}
