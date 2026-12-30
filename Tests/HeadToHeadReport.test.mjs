import assert from 'node:assert/strict';
import test from 'node:test';
import { summary } from './HeadToHeadReport.mjs';

test('exclude warm-ups, count misses, and compare only the same successes with the median of both middle values', () => {
  const rows = [];
  for (const agent of ['a', 'b']) for (const [round, ms] of [7, 30, 70, 15].entries()) {
    rows.push({ agent, task: 'tab', round, started: true, right: agent === 'a' || round !== 3, goalMs: ms, firstMs: ms, saidMs: ms });
  }
  const text = summary(rows);
  assert(text.includes('a | 3 of 3 | 30 ms | 30 ms | 70 ms'));
  assert(text.includes('b | 2 of 3 | 50 ms | 50 ms | 70 ms'));
  assert(text.includes('Only the 2 runs every app got right'));
  assert(text.includes('a | 2 of 2 | 50 ms | 50 ms | 70 ms'));
});
