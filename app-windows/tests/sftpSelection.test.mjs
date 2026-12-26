import test from 'node:test';
import assert from 'node:assert/strict';
import { pick, retain, selectAll } from '../src/SftpSelection.ts';

const order = ['A', 'B', 'C', 'D'];

test('反向缩短范围和并入已有选区', () => {
  const first = pick(selectAll(), order, 'B');
  const forward = pick(first, order, 'D', false, true);
  assert.deepEqual([...forward.paths], ['B', 'C', 'D']);
  const back = pick(forward, order, 'A', false, true);
  assert.deepEqual([...back.paths], ['A', 'B']);
  assert.equal(back.start, 'B');
  assert.deepEqual(pick(back, order, 'D', true, true).paths, new Set(order));
  assert.deepEqual([...first.paths], ['B']);
});

test('移除范围起点后按显示顺序选择新起点，取消过滤不复活', () => {
  const selection = pick(selectAll(['C', 'B', 'A']), order, 'C', true);
  assert.equal(selection.start, 'A');
  const hidden = retain(selection, ['B']);
  assert.equal(hidden.start, undefined);
  assert.deepEqual([...retain(hidden, order).paths], ['B']);
  assert.deepEqual([...pick(hidden, order, 'D', true, true).paths], ['D']);
});
