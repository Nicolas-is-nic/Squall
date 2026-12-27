import type { Bookmark, Connection, PaneSlot, Tab, Workspace, WorkspacePane } from "./types";

export function bookmarkConnection(bookmark: Bookmark): Connection {
  return {
    kind: "ssh", host: bookmark.host, port: bookmark.port || 22,
    username: bookmark.username, password: "", bookmarkId: bookmark.id,
  };
}

function source({ connection }: PaneSlot): WorkspacePane {
  if (connection?.kind === "local") return { kind: "local" };
  if (connection?.bookmarkId) return { kind: "bookmark", bookmarkId: connection.bookmarkId };
  return { kind: "empty" };
}

export function captureWorkspace(name: string, tabs: Tab[], activeId: string | null): Workspace {
  return {
    version: 1,
    name: name.trim().normalize(),
    selectedTab: Math.max(0, tabs.findIndex(tab => tab.id === activeId)),
    tabs: tabs.map(({ title, focusedPane, split, panes }) => ({
      title, focusedPane, split: structuredClone(split), panes: panes.map(source),
    })),
  };
}

// 宿主校验结构后才返回快照。每次打开分配独立的渲染标识与事件通道。
export function restoreWorkspace(item: Workspace, bookmarks: Bookmark[]) {
  let skipped = 0;
  const tabs = item.tabs.map((tab): Tab => {
    const panes = tab.panes.map((pane): PaneSlot => {
      let connection: Connection | null = null;
      if (pane.kind === "local") connection = { kind: "local" };
      if (pane.kind === "bookmark") {
        const current = bookmarks.find(b => b.id === pane.bookmarkId);
        if (current?.host.trim()) connection = bookmarkConnection(current);
        else skipped++;
      }
      return {
        id: crypto.randomUUID(), clientKey: crypto.randomUUID(), connection,
        restored: connection !== null,
        sessionId: null, phase: connection ? "connecting" : "closed",
      };
    });
    return {
      id: crypto.randomUUID(), title: tab.title, split: structuredClone(tab.split), panes,
      focusedPane: tab.focusedPane, phase: panes[0].phase, view: "terminal", sftpOpened: false, hopCount: 0,
    };
  });
  return { tabs, activeId: tabs[item.selectedTab].id, skipped };
}
