import test from 'node:test';
import assert from 'node:assert/strict';
import { registerHooks } from 'node:module';

// 在独立的测试进程中替换宿主、界面和历史存储，保留队列的真实事件分发逻辑。
const modules = {
  react: `export const useRef = current => ({current});
    export const useEffect = fn => fn();
    export const useState = value => [value, next => {
      if (typeof next === 'function') next([]);
      else globalThis.rows = next;
    }];`,
  '@tauri-apps/api/core': 'export const invoke = (...args) => globalThis.host(...args)',
  '@tauri-apps/api/event': 'export const listen = async (_, fn) => { globalThis.receive = fn; return () => {}; }',
  './L10n': 'export const makeT = () => key => key',
};
registerHooks({
  resolve(name, context, next) {
    if (Object.hasOwn(modules, name)) return { url: 'data:text/javascript,' + encodeURIComponent(modules[name]), shortCircuit: true };
    return next(name === './SftpBatch' ? './SftpBatch.ts' : name, context);
  },
});
const { useTransferQueue } = await import('../src/useTransferQueue.ts');
const tick = () => new Promise((resolve) => setImmediate(resolve));
function fixture() {
  globalThis.window = { setInterval() {} };
  Object.defineProperty(globalThis, 'localStorage', { configurable: true, value: { getItem() {}, setItem() {} } });
  const calls = [], results = [], gates = [];
  globalThis.host = async (command, args) => {
    calls.push([command, args]);
    if (command === 'sftp_task_new') {
      const gate = Promise.withResolvers();
      gates.push(gate);
      return gate.promise;
    }
  };
  const queue = useTransferQueue('zh');
  const add = (session, path) => queue.enqueue(session, 'upload', path, path, 5, 0, undefined, undefined,
    (state) => results.push([session, state]));
  const done = (session, task, code) => globalThis.receive({ payload: { session_id: session, event: JSON.stringify({
    type: 'sftp_task_done', payload: { task_id: task, ok: !code, code },
  }) } });
  return { queue, calls, results, gates, add, done };
}

test('创建中暂停与回执前继续均不重发，回执后继续只结算一次', async () => {
  const { queue, calls, results, gates, add, done } = fixture();
  add(1, '/a');
  await queue.pauseTransfer(rows[0]);
  await queue.resumeTransfer(rows[0]);
  assert.equal(gates.length, 1);
  gates[0].resolve(10);
  await tick();
  assert.equal(calls.at(-1)[0], 'transfer_cancel');
  await queue.resumeTransfer(rows[0]);
  assert.equal(gates.length, 1);
  done(1, 10, 4004);
  assert.deepEqual(results, []);
  await queue.resumeTransfer(rows[0]);
  assert.equal(gates.length, 2);
  done(1, 11);
  gates[1].resolve(11);
  await tick();
  done(1, 11);
  assert.deepEqual(results, [[1, 'done']]);
});

test('创建中取消等待实际停写，另一会话同号回执不能释放目标', async () => {
  const { queue, results, gates, add, done } = fixture();
  add(1, '/a');
  add(2, '/b');
  await queue.cancelTransfer(rows[0]);
  assert.equal(gates.length, 2);
  gates[0].resolve(1);
  gates[1].resolve(1);
  await tick();
  done(2, 1);
  assert.equal(queue.occupied('1:/a'), true);
  done(1, 1, 4004);
  assert.equal(queue.occupied('1:/a'), false);
  assert.deepEqual(results, [[2, 'done'], [1, 'cancelled']]);
});

test('断线结束派发与等待，迟到任务号不重复结算', async () => {
  const { queue, results, gates, add, done } = fixture();
  let stopped = 0;
  queue.preparing.set(1, () => stopped++);
  add(1, '/a');
  add(2, '/b');
  queue.dropSession(1);
  gates[0].resolve(7);
  gates[1].resolve(7);
  await tick();
  done(1, 7);
  done(2, 7);
  assert.equal(stopped, 1);
  assert.deepEqual(results, [[1, 'cancelled'], [2, 'done']]);
});

for (const outcome of ['成功回执', '受理失败']) {
  test(`取消后收到${outcome}仍只结算一次取消`, async () => {
    const { queue, results, gates, add, done } = fixture();
    add(1, '/a');
    await queue.cancelTransfer(rows[0]);
    assert.equal(queue.occupied('1:/a'), true);
    if (outcome === '成功回执') {
      done(1, 1);
      gates[0].resolve(1);
    } else {
      gates[0].reject(new Error('受理失败'));
    }
    await tick();
    done(1, 1);
    assert.deepEqual(results, [[1, 'cancelled']]);
    assert.equal(queue.occupied('1:/a'), false);
    assert.equal(rows.length, 0);
  });
}
