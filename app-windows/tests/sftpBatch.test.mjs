import test from 'node:test';
import assert from 'node:assert/strict';
import { prepareBatch, targetKey, validName } from '../src/SftpBatch.ts';

const file = (name, isDir = false) => ({ name, isDir, isSymlink: false, size: 7, permissions: isDir ? 0o040755 : 0o100644 });
const source = (name, folder) => ({ entry: file(name, folder), path: `/src/${name}` });
function fixture(sources, overrides = {}) {
  const tasks = [], results = [], dirs = [], reserved = new Set();
  const queue = {
    reserved, preparing: new Map(), occupied: (key) => reserved.has(key),
    enqueue: (...args) => tasks.push({ local: args[2], remote: args[3], offset: args[5], done: args[8] }),
  };
  const options = {
    kind: 'download', sessionId: 1, target: 'C:\\out', sources, queue, behavior: 'ask',
    t: (key) => key, progress: () => {}, probe: async () => null, children: async () => [],
    mkdir: async (path) => { dirs.push(path); }, ask: async () => ({ choice: 'skip' }),
    finish: (result, changed) => results.push({ result, changed }), ...overrides,
  };
  return { tasks, results, dirs, queue, options, run: () => prepareBatch(options) };
}

test('本地等价名跨会话判重，远程按精确路径及会话判重', () => {
  assert.equal(targetKey('download', 1, 'C:/É'), targetKey('download', 2, 'c:\\e\u0301'));
  assert.notEqual(targetKey('upload', 1, '/a'), targetKey('upload', 2, '/a'));
  assert.notEqual(targetKey('upload', 1, '/a'), targetKey('upload', 1, '/A'));
  for (const name of ['..', 'a/b', '..\\outside', 'COM1.txt', 'LPT1', 'a:b', 'a.', 'a ']) assert.equal(validName(name, true), false);
  assert.equal(validName('a|b', false), true);
});

test('顶层与子目录共用覆盖，等长也从头传输，等到最终回执才刷新', async () => {
  let prompts = 0;
  const f = fixture([source('a'), source('dir', true), source('empty', true)], {
    probe: async (path) => path.endsWith('a') ? file('a') : null,
    ask: async (_, __, protectedPath, multiple) => {
      prompts++;
      assert.equal(protectedPath, false);
      assert.equal(multiple, true);
      return { choice: 'overwrite', apply: true };
    },
    children: async (path) => path.endsWith('/dir') ? [file('a')] : [],
  });
  await f.run();
  assert.equal(prompts, 1);
  assert.deepEqual(f.dirs, ['C:\\out\\dir', 'C:\\out\\empty']);
  assert.deepEqual(f.tasks.map((x) => [x.local, x.offset]), [['C:\\out\\a', 0], ['C:\\out\\dir\\a', 0]]);
  f.tasks[0].done('done');
  assert.equal(f.results.length, 0);
  assert.equal(f.queue.reserved.size, 4);
  f.tasks[1].done('failed', '失败');
  assert.deepEqual(f.results[0].result.details, ['dir/a  失败']);
  assert.equal(f.queue.reserved.size, 0);
});

test('全部覆盖不能抢占链接和同批目标，重命名避让已存在的候选名', async () => {
  const seen = [];
  const f = fixture([source('A'), source('a'), source('link')], {
    behavior: 'overwrite',
    probe: async (path) => path.endsWith('link') ? { isSymlink: true } : path.endsWith('-1') ? file('a-1') : null,
    ask: async (entry, _, protectedPath) => {
      seen.push(protectedPath);
      return { choice: entry.name === 'a' ? 'rename' : 'skip' };
    },
  });
  await f.run();
  assert.deepEqual(seen, [true, true]);
  assert.deepEqual(f.tasks.map((x) => x.local), ['C:\\out\\A', 'C:\\out\\a-2']);
});

test('枚举与属性读取失败均可定位，其他分支继续，链接源不跟随', async () => {
  const f = fixture([source('dir', true), source('lost'), source('link'), source('ok')], {
    kind: 'upload', target: '/dest',
    sourceInfo: async (path) => {
      const name = path.split('/').at(-1);
      if (name === 'lost') throw new Error('属性错误');
      return { ...file(name, name === 'dir'), isSymlink: name === 'link' };
    },
    children: async () => { throw new Error('拒绝读取'); },
  });
  await f.run();
  assert.deepEqual(f.tasks.map((x) => x.remote), ['/dest/ok']);
  f.tasks[0].done('done');
  assert.equal(f.results[0].result.failed, 2);
  assert.equal(f.results[0].result.skipped, 1);
});

test('准备中拦截重复请求，停止后迟到的查询不能派发', async () => {
  const gate = Promise.withResolvers();
  const f = fixture([source('x'), source('y')], { probe: () => gate.promise });
  const pending = f.run();
  await f.run();
  f.queue.preparing.get(1)();
  gate.resolve(null);
  await pending;
  assert.equal(f.tasks.length, 0);
  assert.equal(f.results.length, 1);
  assert.equal(f.results[0].result.cancelled, 0);
  assert.deepEqual(f.results[0].result.details, ['sftp.batch.stopped']);
  assert.equal(f.queue.preparing.size, 0);
});

test('早到完成不提前结束，清空时保留在途目标并解除冲突等待', async () => {
  const f = fixture([source('first'), source('second'), source('third')], {
    probe: async (path) => path.endsWith('second') ? file('second') : null,
    ask: async () => {
      assert.equal(f.queue.reserved.size, 1);
      f.queue.preparing.get(1)();
      return { choice: 'overwrite' };
    },
  });
  await f.run();
  assert.equal(f.tasks.length, 1);
  assert.equal(f.results.length, 0);
  f.tasks[0].done('done');
  assert.equal(f.results.length, 1);
  assert.equal(f.queue.reserved.size, 0);
});

test('远端类型缺失或为特殊文件时不下载、不覆盖，其他文件继续', async () => {
  const unknown = { ...file('unknown'), permissions: 0 };
  const f = fixture([{ path: '/src/unknown', entry: unknown }, source('ok')]);
  await f.run();
  assert.deepEqual(f.tasks.map((task) => task.remote), ['/src/ok']);
  f.tasks[0].done('done');
  assert.equal(f.results[0].result.failed, 1);
  const g = fixture([source('bad'), source('ok')], {
    kind: 'upload', target: '/dest', behavior: 'overwrite', sourceInfo: async () => file('local'),
    probe: async (path) => path.endsWith('bad') ? { ...file('bad'), permissions: 0o010644 } : null,
  });
  await g.run();
  assert.deepEqual(g.tasks.map((task) => task.remote), ['/dest/ok']);
  g.tasks[0].done('done');
  assert.equal(g.results[0].result.failed, 1);
});


test('目录链接阻断该分支，全部覆盖也不能沿链接写入', async () => {
  const f = fixture([source('dir', true), source('other')], {
    behavior: 'overwrite',
    probe: async (path) => path.endsWith('dir') ? { ...file('dir', true), isSymlink: true } : null,
    children: async () => [file('child')],
  });
  await f.run();
  assert.deepEqual(f.dirs, []);
  assert.deepEqual(f.tasks.map((task) => task.remote), ['/src/other']);
  f.tasks[0].done('done');
  assert.equal(f.results[0].result.skipped, 1);
  assert.deepEqual(f.results[0].result.details, ['dir  sftp.batch.busy']);
});

test('同一会话下一批重新询问，批量合并被拒绝，单文件仍可合并', async () => {
  const f = fixture([source('a'), source('b')], {
    probe: async () => file('existing'),
    ask: async () => ({ choice: 'skip', apply: true }),
  });
  await f.run();
  assert.equal(f.results[0].result.skipped, 2);
  f.options.ask = async () => ({ choice: 'merge', apply: true });
  await f.run();
  assert.equal(f.results[1].result.failed, 2);
  let skipped = 0;
  f.queue.pushHistory = () => skipped++;
  f.options.sources = [source('single')];
  await f.run();
  assert.equal(skipped, 1);
  assert.equal(f.tasks.length, 0);
});

test('一百项按选区顺序派发，最后一项完成后只刷新一次', async () => {
  const sources = Array.from({ length: 100 }, (_, index) => source(`f${index}`));
  const f = fixture(sources);
  await f.run();
  assert.deepEqual(f.tasks.map((item) => item.remote), sources.map((item) => item.path));
  for (const task of f.tasks) {
    assert.equal(f.results.length, 0);
    task.done('done');
  }
  assert.equal(f.results.length, 1);
  assert.equal(f.results[0].changed, true);
  assert.equal(f.results[0].result.success, 100);
  assert.equal(f.queue.reserved.size, 0);
});
