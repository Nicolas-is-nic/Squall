import type { LocalEntry as Entry } from "./types";
import type { TransferQueueApi } from "./useTransferQueue";

type Kind = "upload" | "download";
export type Choice = "skip" | "rename" | "overwrite" | "merge";
export type BatchReport = { success: number; skipped: number; failed: number; cancelled: number; details: string[] };
export type BatchSource = { path: string; entry: Entry };

type Options = {
  sessionId: number;
  kind: Kind;
  target: string;
  sources: BatchSource[];
  queue: Pick<TransferQueueApi, "enqueue" | "preparing" | "reserved" | "occupied" | "pushHistory">;
  behavior: string;
  probe: (path: string) => Promise<Entry | null>;
  sourceInfo: (path: string) => Promise<Entry | null>;
  children: (path: string) => Promise<Entry[]>;
  mkdir: (path: string) => Promise<void>;
  ask: (entry: Entry, dest: Entry | null, protectedPath: boolean, multiple: boolean,
        signal: AbortSignal) => Promise<{ choice: Choice; apply: boolean }>;
  progress: (count: number | null) => void;
  finish: (report: BatchReport | null, changed: boolean) => void;
  t: (key: string) => string;
};

export function targetKey(kind: Kind, session: number, path: string) {
  if (kind === "upload") return `${session}:${path}`;
  return path.replaceAll("/", "\\").normalize("NFC").toUpperCase();
}

export function validName(name: string, windows: boolean) {
  if (!name || name === "." || name === ".." || name.includes("/") || name.includes("\0")) return false;
  return !windows || (!/[<>:"\\|?*\x00-\x1f]|[. ]$/.test(name) &&
    !/^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³]|conin\$|conout\$) *(\.|$)/i.test(name));
}

function knownRemoteType(entry: Entry) {
  return entry.isDir || entry.isSymlink || (entry.permissions & 0o170000) === 0o100000;
}

function join(parent: string, name: string, local: boolean) {
  const separator = parent.endsWith("/") || (local && parent.endsWith("\\")) ? "" : local ? "\\" : "/";
  return parent + separator + name;
}

export async function prepareBatch(options: Options) {
  const { sessionId, queue, kind, sources, target, behavior, t } = options;
  if (queue.preparing.has(sessionId) || !sources.length) return;
  const upload = kind === "upload";
  const controller = new AbortController();
  const { signal } = controller;
  const keys = new Set<string>();
  const report: BatchReport = { success: 0, skipped: 0, failed: 0, cancelled: 0, details: [] };
  let multiple = sources.length > 1 || sources[0].entry.isDir;
  let decision: Choice | undefined = behavior === "overwrite" || behavior === "skip" ? behavior : undefined;
  let checked = 0;
  let pending = 0;
  let enumerated = false;
  let changed = false;
  let finished = false;
  queue.preparing.set(sessionId, () => controller.abort());
  options.progress(0);

  function finish() {
    if (finished || !enumerated || pending) return;
    finished = true;
    for (const key of keys) queue.reserved.delete(key);
    options.finish(multiple || report.details.length ? report : null, changed);
  }

  function fail(relative: string, message: string) {
    report.failed++;
    report.details.push(`${relative}  ${message}`);
  }

  async function probeTarget(path: string) {
    const entry = await options.probe(path);
    signal.throwIfAborted();
    if (upload && entry && !knownRemoteType(entry)) throw new Error(t("sftp.batch.unknownType"));
    return entry;
  }

  async function visit(source: BatchSource, parent: string, relative: string): Promise<void> {
    if (signal.aborted) return;
    const { path, entry } = source;
    options.progress(++checked);
    try {
      if (!validName(entry.name, !upload)) throw new Error(t("sftp.batch.invalid"));
      const item = upload ? await options.sourceInfo(path) : entry;
      signal.throwIfAborted();
      if (!item) throw new Error(t("sftp.batch.invalid"));
      if (!upload && !knownRemoteType(item)) throw new Error(t("sftp.batch.unknownType"));
      if (item.isSymlink) {
        report.skipped++;
        report.details.push(`${relative}  ${t("sftp.batch.link")}`);
        return;
      }
      if (item.isDir) multiple = true;
      let suffix = 0;
      while (!signal.aborted) {
        const dot = entry.name.lastIndexOf(".");
        const split = dot > 0 ? dot : entry.name.length;
        const name = suffix ? `${entry.name.slice(0, split)}-${suffix}${entry.name.slice(split)}` : entry.name;
        const dest = join(parent, name, !upload);
        const key = targetKey(kind, sessionId, dest);
        const existing = await probeTarget(dest);
        signal.throwIfAborted();
        const protectedPath = queue.occupied(key) || !!existing?.isSymlink;
        if (suffix && (protectedPath || existing)) { suffix++; continue; }
        if (!protectedPath && existing && item.isDir !== existing.isDir) {
          fail(relative, t("sftp.batch.type"));
          return;
        }
        let offset = 0;
        if (protectedPath || (existing && !item.isDir)) {
          const answer: { choice: Choice; apply: boolean } = !protectedPath && decision ? { choice: decision, apply: false }
            : await options.ask(item, existing, protectedPath, multiple, signal);
          signal.throwIfAborted();
          const { choice } = answer;
          if (answer.apply && !protectedPath && (choice === "skip" || choice === "overwrite")) decision = choice;
          if (choice === "rename") { suffix = 1; continue; }
          if (choice === "skip" || protectedPath) {
            report.skipped++;
            if (protectedPath) report.details.push(`${relative}  ${t("sftp.batch.busy")}`);
            return;
          }
          if (choice === "merge") {
            if (multiple || !existing) throw new Error(t("sftp.batch.invalid"));
            if (existing.size >= item.size && (upload || item.size > 0)) {
              queue.pushHistory({
                id: "", sessionId, kind, name, localPath: upload ? path : dest, remotePath: upload ? dest : path,
                total: item.size, offset: 0, transferred: item.size, speed: 0, state: "done", message: "",
              }, true, t("sftp.skipSameSize"));
              report.skipped++;
              return;
            }
            if (upload) offset = existing.size;
          }
          const latest = await probeTarget(dest);
          signal.throwIfAborted();
          if (latest?.isDir || latest?.isSymlink) throw new Error(t("sftp.batch.busy"));
        }
        if (queue.occupied(key)) continue;
        queue.reserved.add(key);
        keys.add(key);
        if (item.isDir) {
          if (!existing) {
            await options.mkdir(dest);
            changed = true;
            signal.throwIfAborted();
          }
          const entries = await options.children(path);
          signal.throwIfAborted();
          if (!entries.length) report.success++;
          for (const child of entries) {
            if (signal.aborted) break;
            await visit({ entry: child, path: join(path, child.name, upload) }, dest, `${relative}/${child.name}`);
          }
        } else {
          pending++;
          changed = true;
          queue.enqueue(sessionId, kind, upload ? path : dest, upload ? dest : path, item.size, offset,
            undefined, undefined, (state, message) => {
              pending--;
              if (state === "done") report.success++;
              else if (state === "cancelled") report.cancelled++;
              else fail(relative, message || t("transfer.failedMsg"));
              finish();
            });
        }
        return;
      }
    } catch (error) {
      if (!signal.aborted) fail(relative, String(error));
    }
  }

  try {
    for (const source of sources) {
      if (signal.aborted) break;
      await visit(source, target, source.entry.name);
    }
  } finally {
    if (signal.aborted) report.details.push(t("sftp.batch.stopped"));
    queue.preparing.delete(sessionId);
    options.progress(null);
    enumerated = true;
    finish();
  }
}
