// Sums up a race: node Tests/HeadToHeadReport.mjs .build/races/FILE.jsonl
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const rank = (values, share) => {
  if (!values.length) return null;
  const ordered = values.toSorted((a, b) => a - b), middle = Math.floor(values.length / 2);
  if (share === 0.5 && values.length % 2 === 0) return (ordered[middle - 1] + ordered[middle]) / 2;
  return ordered[Math.ceil(values.length * share) - 1];
};
const show = value => value === null ? '-' : `${value} ms`;

/** Times count only runs that came out right; how many did stands beside them, so a fast wrong app never looks fast. */
export function summary(rows) {
  const runs = rows.filter(row => row.round > 0), names = [...new Set(runs.map(row => row.agent))], lines = [];
  const table = (title, set) => {
    lines.push(title, '| App | Right | First action | Goal reached | Goal, 90th | Says done |', '| --- | --- | --- | --- | --- | --- |');
    for (const name of names) {
      const mine = set.filter(row => row.agent === name), good = mine.filter(row => row.right);
      const times = field => good.map(row => row[field]).filter(Number.isFinite);
      lines.push(`| ${name} | ${good.length} of ${mine.length} | ${show(rank(times('firstMs'), 0.5))} | ${show(rank(times('goalMs'), 0.5))} | ${show(rank(times('goalMs'), 0.9))} | ${show(rank(times('saidMs'), 0.5))} |`);
    }
    lines.push('');
  };
  table('All tasks (medians)', runs);
  // Apps fail on different tasks, so the whole-race medians are over different work: this one is over the runs every app got right.
  const key = row => row.round + row.task, shared = new Set(runs.map(key).filter(k => names.every(name => runs.some(row => key(row) === k && row.agent === name && row.right))));
  table(`Only the ${shared.size} runs every app got right`, runs.filter(row => shared.has(key(row))));
  for (const task of new Set(runs.map(row => row.task))) table(task, runs.filter(row => row.task === task));
  const idle = runs.filter(row => !row.started).length, late = runs.filter(row => row.timedOut).length;
  if (late) lines.push(`${late} runs were stopped at the time limit.`);
  if (idle) lines.push(`${idle} runs never started.`);
  return lines.join('\n');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)
  console.log(summary(readFileSync(process.argv[2], 'utf8').split('\n').filter(Boolean).map(line => JSON.parse(line))));
