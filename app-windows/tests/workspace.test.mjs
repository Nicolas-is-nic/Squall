import test from "node:test";
import assert from "node:assert/strict";
import { captureWorkspace, restoreWorkspace } from "../src/Workspace.ts";

const pane = index => ({ kind: "pane", index });
const source = { kind: "ssh", host: "old.invalid", username: "old", password: "omitted", bookmarkId: "one" };
const slot = connection => ({ id: "old", clientKey: "key", sessionId: 7, connection });
function tabs() {
  return [
    { id: "a", title: "开发", focusedPane: 2, view: "sftp", sftpOpened: true,
      split: { kind: "split", axis: "horizontal", ratio: 0.37, top: pane(1),
        bottom: { kind: "split", axis: "vertical", ratio: 0.6, top: pane(0), bottom: pane(2) } },
      panes: [slot(source), slot({ kind: "local" }), slot(source)] },
    { id: "b", title: "日志", focusedPane: 0, split: pane(0), panes: [slot({ ...source, bookmarkId: undefined })] },
    { id: "c", title: "空", focusedPane: 0, split: pane(0), panes: [slot(null)] },
  ];
}

test("快照只包含布局、标题和来源，首页回落到第一个标签", () => {
  const original = tabs();
  const item = captureWorkspace("  值班 ", original, null);
  assert.equal(item.name, "值班");
  assert.equal(item.selectedTab, 0);
  assert.deepEqual(item.tabs[0].panes, [{ kind: "bookmark", bookmarkId: "one" }, { kind: "local" }, { kind: "bookmark", bookmarkId: "one" }]);
  assert.deepEqual(item.tabs.slice(1).map(tab => tab.panes), [[{ kind: "empty" }], [{ kind: "empty" }]]);
  assert.doesNotMatch(JSON.stringify(item), /password|old.invalid|omitted|sessionId|clientKey|sftp/);
  original[0].split.ratio = 0.9;
  assert.equal(item.tabs[0].split.ratio, 0.37);
});

test("按最新书签恢复，保留顺序与焦点，重复打开各自独立", () => {
  const item = captureWorkspace("值班", tabs(), "b");
  const bookmarks = [{ id: "one", host: "new.invalid", port: 2222, username: "new" }];
  const opened = restoreWorkspace(item, bookmarks);
  const again = restoreWorkspace(item, bookmarks);
  assert.equal(opened.skipped, 0);
  assert.equal(opened.activeId, opened.tabs[1].id);
  assert.notEqual(opened.activeId, again.activeId);
  assert.deepEqual(opened.tabs.map(tab => tab.title), ["开发", "日志", "空"]);
  const first = opened.tabs[0];
  assert.equal(first.focusedPane, 2);
  assert.deepEqual(first.split, item.tabs[0].split);
  assert.equal(first.view, "terminal");
  assert.equal(first.sftpOpened, false);
  assert.deepEqual(first.panes[2].connection, { kind: "ssh", host: "new.invalid", port: 2222, username: "new", bookmarkId: "one", password: "" });
  assert.equal(first.panes[0].restored, true);
  assert.equal(opened.tabs[1].panes[0].restored, false);
  const slots = [...opened.tabs, ...again.tabs].flatMap(tab => tab.panes);
  assert.equal(new Set(slots.map(s => s.id)).size, 10);
  assert.equal(new Set(slots.map(s => s.clientKey)).size, 10);
  assert.ok(slots.every(s => s.sessionId === null));
});

test("缺失和空主机书签留空，不影响本地窗格", () => {
  const item = captureWorkspace("值班", tabs(), "a");
  for (const bookmarks of [[], [{ id: "one", host: " " }], [{ id: "two", host: source.host }]]) {
    const { tabs, skipped } = restoreWorkspace(item, bookmarks);
    assert.equal(skipped, 2);
    assert.deepEqual(tabs[0].panes.map(p => p.connection), [null, { kind: "local" }, null]);
    assert.equal(tabs[0].phase, "closed");
  }
});
