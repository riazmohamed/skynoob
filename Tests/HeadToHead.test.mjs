import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { runInNewContext } from 'node:vm';
import { arm, send, skynoob, usedModel } from './HeadToHead.mjs';

const line = body => ({ text: JSON.stringify(body) });

test('a race never reuses or closes an existing temporary session', async () => {
  const commands = [];
  const app = skynoob({ say: text => commands.push(text), next: () => line({ kind: 'temporary', was: true }) });
  await assert.rejects(app.open(), /already has a temporary session/);
  await app.close();
  assert.deepEqual(commands, ['temporary on']);
});

test('a missing run log does not prevent the first request or its cancellation', async () => {
  const commands = [];
  const app = skynoob({ say: text => commands.push(text), next: () => line({ kind: 'stopped' }) }, 'missing-log/runs.jsonl');
  const { sent, done } = app.ask('Scroll down');
  await sent;
  await app.halt();
  assert.equal(await done, null);
  assert.deepEqual(commands, ['ask Scroll down', 'stop']);
});

test('a trial needs both page signals and no JavaScript error', async () => {
  const page = (armed, ready) => ({ say() {}, next: match => [armed, ready].find(row => row && match(row.text)) });
  const armed = line({ kind: 'armed' }), ready = line({ kind: 'ready', error: '' });
  for (const broken of [page(null, ready), page(armed, null), page(armed, line({ kind: 'ready', error: 'bad script' }))])
    await assert.rejects(arm(broken, 'scroll', 1), /did not load/);
  await arm(page(armed, ready), 'scroll', 1);
});

test('a missing send or completion must be stopped before the next turn', async () => {
  for (const sent of [null, { at: 123 }]) {
    const agent = { ask: () => ({ sent, done: null }), halt() { throw new Error('not stopped'); } };
    await assert.rejects(send(agent, 'test'), /not stopped/);
  }
  const done = { at: 125 };
  const result = await send({ ask: () => ({ sent: { at: 123 }, done }), halt: assert.fail }, 'test');
  assert.deepEqual(result, { began: 123, said: done });
});

test('only the two managed clients have a configured model', () => {
  assert.equal(usedModel('skynoob'), 'unknown');
  assert.equal(usedModel('dardo'), 'unknown');
  assert.equal(usedModel('stand-in'), 'none');
  assert.notEqual(usedModel('freefall'), 'unknown');
  assert.equal(usedModel('freefall'), usedModel('openskydive'));
});

test('returning to the top loses a previously reached scroll goal', () => {
  const events = [], listeners = {};
  const script = readFileSync(new URL('RacePage.swift', import.meta.url), 'utf8').split('<script>')[1].split('</script>')[0];
  runInNewContext(script + `
    armed = true; state = fresh(); goal = {...fresh(), ...goals.scroll};
    for (const y of [0, 200, 250, 0]) { scrollY = y; listeners.scroll(); }
  `, { listeners, addEventListener: (name, fn) => { listeners[name] = fn; }, document: { getElementById: () => ({}) },
    webkit: { messageHandlers: { race: { postMessage: event => events.push(event.kind) } } } });
  assert.deepEqual(events, ['goal', 'lost']);
});
