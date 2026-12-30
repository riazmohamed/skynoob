// Races Skynoob against other open-source apps: the same typed requests, on the same page, timed by the page and not by the apps.
// node Tests/HeadToHead.mjs --agents stand-in,skynoob,freefall,openskydive,dardo --rounds 5 [--tasks scroll,tab] [--model gpt-6.1-terra] [--decider local]
// Skynoob is the installed app and Dardo has to be open; Freefall and Open Skydive are started here. Compile Tests/RacePage.swift and Tests/RaceTyper.swift
// into .build first. The apps other than the stand-in use a real model and act on the screen: leave the Mac alone while it runs.
// Rivals get `local`, their own safety check on this Mac: it is their fastest, and no key of the owner's is handed to them.
import { spawn } from 'node:child_process';
import { appendFileSync, mkdirSync, readFileSync, readdirSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { createInterface } from 'node:readline';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { summary } from './HeadToHeadReport.mjs';

const option = (name, fallback) => { const i = process.argv.indexOf('--' + name); return i < 0 ? fallback : process.argv[i + 1]; };
const requests = {
  scroll: 'Scroll down', tab: 'Click Deliveries', toggle: 'Turn on email notifications',
  type: 'Type see you on Thursday at two in the message box', pick: 'Add the green kettle to the cart',
  search: 'Search for climbing', choose: 'Choose the vegetarian meal', form: 'Put Marta Ruiz in the name, choose Friday and press Save',
};
const rivals = option('rivals', join(homedir(), '.cache/skynoob-rivals-env'));
const model = option('model', 'gpt-6.1-terra'), decider = option('decider', 'local');
const limit = Number(option('limit', 30)) * 1000, rounds = Number(option('rounds', 1));
const names = option('agents', 'stand-in').split(','), tasks = option('tasks', Object.keys(requests).join(',')).split(',');
const wait = ms => new Promise(done => setTimeout(done, ms));
async function within(done, ms) {
  let timer;
  try { return await Promise.race([done, new Promise(resolve => { timer = setTimeout(resolve, ms, null); })]); }
  finally { clearTimeout(timer); }
}
const warmup = option('warmup', tasks[0]);
const unknown = [warmup, ...tasks].find(task => !Object.hasOwn(requests, task));
if (unknown) throw new Error(`No task called ${unknown}`);

/** A program whose lines can be waited for, each with the moment it came. */
function program(command, args, { echo = '' } = {}) {
  const child = spawn(command, args, { stdio: ['pipe', 'pipe', 'pipe'] });
  const waiting = new Set(), lines = [];
  let over = false;
  const hear = text => {
    const line = { text, at: Date.now() };
    lines.push(line);
    if (echo && process.argv.includes('--log')) console.log(`  ${echo}: ${text.slice(0, 220)}`);
    for (const entry of [...waiting]) if (entry.test(text)) { waiting.delete(entry); entry.done(line); }
  };
  for (const stream of [child.stdout, child.stderr]) createInterface({ input: stream }).on('line', hear);
  child.stdin.on('error', () => {});
  const ended = new Promise(done => child.on('close', code => { over = true; for (const entry of waiting) entry.done(null); waiting.clear(); done(code); }));
  child.on('error', error => hear('could not start: ' + error.message));
  return {
    lines, ended,
    say: text => child.stdin.write(text + '\n'),
    /** The first line from now on that passes, or null when time is up or the program is over. */
    next: (test, ms) => over ? Promise.resolve(null) : new Promise(done => {
      const entry = { test, done: line => { clearTimeout(timer); done(line); } };
      const timer = setTimeout(() => { waiting.delete(entry); done(null); }, ms);
      waiting.add(entry);
    }),
    async stop() {
      if (over) return;
      child.kill('SIGTERM');
      await within(ended, 3000);
      if (!over) { child.kill('SIGKILL'); await within(ended, 3000); }
      if (!over) throw new Error(`Could not stop ${command}`);
    },
  };
}

/** Freefall and Open Skydive: their own brain and headless client, connected once and kept warm, asked the way their app is when someone types. */
function brainAndClient(name, brain, client, port) {
  let server, app;
  const seen = new Set();
  return {
    async open() {
      server = program(brain, ['serve', '--port', String(port), '--provider', `chatgpt:${model}`, '--decider', decider], { echo: name });
      if (!await server.next(text => /listening/i.test(text), 30_000)) throw new Error(`${name}'s brain did not start: ${server.lines.at(-1)?.text}`);
      app = program(client, ['connect', '--brain', `ws://127.0.0.1:${port}`, '--mode', 'background', '--target-app', 'RacePage', '--confirm', 'yes', '--stdin'], { echo: name });
      if (!await app.next(text => /session\.created/.test(text), 20_000)) throw new Error(`${name}'s client did not connect: ${app.lines.at(-1)?.text}`);
      await wait(8000);
    },
    ask(request) {
      const sent = app.next(text => text.includes('input.text.append'), 5000);
      // Each event lists the earlier tasks again, so only the end of the one that began with this request counts.
      let mine;
      const done = app.next(text => {
        const [, id, state] = text.match(/\btask (\S+) (\w+)/) ?? [];
        if (id && !seen.has(id)) { seen.add(id); mine = id; }
        return Boolean(id) && id === mine && /^(done|completed|stopped|failed|cancelled|error)$/.test(state);
      }, limit);
      app.say(request);
      return { sent, done };
    },
    async halt() { await this.close(); seen.clear(); await this.open(); },
    close: async () => { await app?.stop(); await server?.stop(); },
  };
}

export function skynoob(typer, log = join(homedir(), 'Library/Application Support/Skynoob/runs.jsonl')) {
  let opened = false, ended = 'finished', active;
  const size = () => statSync(log, { throwIfNoEntry: false })?.size ?? 0;
  const order = async (text, kind) => {
    const answer = typer.next(line => heard(kind)(line) || heard('failed')(line), 10_000);
    typer.say(text);
    const line = await answer;
    if (!line || heard('failed')(line.text)) throw new Error(`Skynoob, ${text.split(' ')[0]}: ${line?.text ?? 'no answer'}`);
    return JSON.parse(line.text);
  };
  return {
    async open() {
      if ((await order('temporary on', 'temporary')).was !== false) throw new Error('Skynoob already has a temporary session. Left it untouched.');
      opened = true;
    },
    ask(request) {
      const start = size(), mine = Symbol();
      active = mine;
      const sent = order('ask ' + request, 'asked').catch(error => { console.log('  ' + error.message); return null; });
      const over = async () => {
        for (const end = Date.now() + limit; active === mine && Date.now() < end; await wait(15)) {
          if (size() <= start) continue;
          const line = readFileSync(log).subarray(start).toString();
          if (!line.includes('\n')) continue;
          ended = JSON.parse(line.split('\n')[0]).outcome;
          return { at: Date.now(), text: ended };
        }
        return null;
      };
      return { sent, done: over() };
    },
    async halt() {
      active = null;
      await order('stop', 'stopped');
      ended = 'stopped';
    },
    async rest() { if (ended !== 'finished') { await order('new', 'new'); ended = 'finished'; } },
    async close() { active = null; if (opened) await order('temporary off', 'temporary'); },
  };
}

const agents = {
  'stand-in': page => ({
    ask() { const at = Date.now(); page.say('solve 500'); return { sent: Promise.resolve({ at }), done: wait(700).then(() => ({ at: Date.now(), text: 'done' })) }; },
  }),
  skynoob: () => skynoob(typer),
  freefall: () => brainAndClient('freefall', join(rivals, 'freefall/bin/freefall'), join(rivals, 'build-freefall/release/freefall-client'), 8791),
  openskydive: () => brainAndClient('openskydive', join(rivals, 'open-skydive/bin/openskydive'), join(rivals, 'build-openskydive/release/openskydive-client'), 8792),
  dardo: () => {
    let tools, id = 1;
    const reply = mine => text => {
      try { return JSON.parse(text).id === mine; } catch { return false; }
    };
    return {
      async open() {
        tools = program(join(rivals, 'dardo/Dardo.app/Contents/MacOS/Dardo'), ['mcp'], { echo: 'dardo' });
        tools.say(JSON.stringify({ jsonrpc: '2.0', id: 0, method: 'initialize', params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'race', version: '1' } } }));
        if (!await tools.next(reply(0), 10_000)) throw new Error('Dardo does not answer: is it open, with "Let other programs use Dardo" on?');
        tools.say(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }));
      },
      ask(request) {
        const mine = ++id, done = tools.next(reply(mine), limit), at = Date.now();
        tools.say(JSON.stringify({ jsonrpc: '2.0', id: mine, method: 'tools/call', params: { name: 'dardo_do', arguments: { request } } }));
        return { sent: Promise.resolve({ at }), done };
      },
      // Dardo ends what it does for a request that is withdrawn.
      async halt() {
        const stopped = tools.next(reply(id), 3000);
        tools.say(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: id } }));
        if (!await stopped) throw new Error('Dardo did not confirm cancellation. Stopping the race.');
      },
      close: () => tools?.stop(),
    };
  },
};

const absent = names.find(name => !Object.hasOwn(agents, name));
if (absent !== undefined) throw new Error(`No app called ${absent}`);
if (new Set(names).size !== names.length) throw new Error('Each app may run only once per turn.');
let page, typer, pid;
const heard = kind => text => text.includes(`"kind":"${kind}"`);
const when = line => line && JSON.parse(line.text).at;

async function inFront() {
  for (let tries = 0; tries < 5; tries++) {
    const moved = typer.next(heard('fronted'), 3000);
    typer.say('front ' + pid);
    await moved; await wait(150);
    const answer = page.next(heard('front'), 3000);
    page.say('front');
    if (JSON.parse((await answer)?.text ?? '{}').front) return true;
  }
  throw new Error('The page would not come to the front, so an app could act in another window. Stopped.');
}

export async function arm(page, task, round) {
  const armed = page.next(heard('armed'), 10_000), ready = page.next(heard('ready'), 10_000);
  page.say('show ' + JSON.stringify({ task, seed: round * 100 + Object.keys(requests).indexOf(task) }));
  const [loaded, started] = await Promise.all([ready, armed]);
  if (!loaded || !started || JSON.parse(loaded.text).error !== '') throw new Error('The test page did not load and arm. Stopped before sending the request.');
}

export async function send(agent, request) {
  const { sent, done } = agent.ask(request);
  let said;
  try {
    const began = (await sent)?.at;
    said = began ? await within(done, limit) : null;
    return { began, said };
  } finally {
    // A missing acknowledgement does not mean the app never received the request.
    if (!said) await agent.halt?.();
  }
}

export const usedModel = name => name === 'stand-in' ? 'none' : ['freefall', 'openskydive'].includes(name) ? model : 'unknown';

async function race(agent, name, task, round) {
  await arm(page, task, round);
  const front = await inFront();
  // As on a page someone has been looking at: every app has had time to read what is on it.
  await wait(2000);
  const still = page.next(heard('front'), 3000);
  page.say('front');
  if (!JSON.parse((await still)?.text ?? '{}').front) throw new Error('The test page lost focus. Stopped before sending the request.');
  const mark = page.lines.length;
  const { began, said } = await send(agent, requests[task]);
  // What lands just after an app says it is done still counts, for and against it.
  await wait(600);
  if (task === 'scroll' && process.argv.includes('--check-focus')) {
    const check = page.next(heard('front'), 3000);
    page.say('front');
    if (!JSON.parse((await check)?.text ?? '{}').front) throw new Error(`The page lost keyboard focus after ${name} scrolled.`);
  }
  const events = page.lines.slice(mark), last = events.findLast(line => heard('goal')(line.text) || heard('lost')(line.text));
  const right = Boolean(began && last && heard('goal')(last.text));
  const since = at => began && at ? Math.round(at - began) : null;
  const find = kind => when(events.find(line => heard(kind)(line.text)));
  await agent.rest?.();
  if (name !== 'stand-in') await wait(1000);
  return { agent: name, task, round, started: Boolean(began), front, right,
    firstMs: since(find('first')), goalMs: right ? since(when(last)) : null, saidMs: since(said?.at), timedOut: Boolean(began && !said), model: usedModel(name) };
}

const mix = list => list.map(value => [Math.random(), value]).sort((a, b) => a[0] - b[0]).map(pair => pair[1]);
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const open = new Map(), rows = [];
  let stopped = false;
  for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => { stopped = true; });
  page = program('.build/RacePage', [], { echo: 'page' });
  typer = program('.build/RaceTyper', [], { echo: 'typer' });
  let file;
  try {
    pid = JSON.parse((await page.next(heard('open'), 10_000))?.text ?? '{}').pid;
    if (!pid) throw new Error('The page did not open: compile Tests/RacePage.swift first');
    mkdirSync('.build/races', { recursive: true });
    file = `.build/races/${new Date().toISOString().replace(/[:.]/g, '-')}-${readdirSync('.build/races').length}.jsonl`;

    for (const name of names) { const agent = agents[name](page); open.set(name, agent); await agent.open?.(); }
    // Every app gets each task that is begun, so a race cut short by --minutes is still even.
    const until = Date.now() + Number(option('minutes', 600)) * 60_000;
    race: for (let round = 0; round <= rounds; round++) {
      // Round 0 warms every app up with one task and is left out of the results.
      for (const task of round ? mix(tasks) : [warmup]) {
       if (stopped || Date.now() > until) break race;
       for (const name of mix(names)) {
        const row = await race(open.get(name), name, task, round);
        rows.push(row);
        appendFileSync(file, JSON.stringify(row) + '\n');
        console.log(`${round ? 'round ' + round : 'warm-up'} · ${task} · ${name}: ${row.right ? 'right' : 'WRONG'} · first ${row.firstMs ?? '-'} ms · goal ${row.goalMs ?? '-'} ms · says done ${row.saidMs ?? '-'} ms`);
       }
      }
    }
  } finally {
    for (const agent of open.values()) await Promise.resolve(agent.close?.()).catch(error => console.log(error.message));
    page.say('quit');
    await page.stop(); await typer.stop();
  }
  console.log('\n' + summary(rows) + '\n' + file);
}
