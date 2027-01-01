import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

// Resolve links against the files the next checkout will actually get.
const files = new Set(execFileSync('git', ['ls-files', '-z'], { encoding: 'utf8' }).split('\0').filter(Boolean));
const guides = [...files].filter(path => path.endsWith('.md'));
const read = file => readFileSync(file, 'utf8');
const headingIDs = new Map();
const errors = [];
const links = [];
const repo = 'https://github.com/tmcinerney/beckon/blob/main/';
let count = 0;

for (const file of guides) {
  const body = read(file);
  for (const [, data] of body.matchAll(/^```json\n([\s\S]*?)^```/gm)) {
    try { JSON.parse(data); } catch { errors.push(file + ' contains invalid example JSON'); }
  }
  const prose = body.replace(/^```[\s\S]*?^```/gm, '');
  for (const [, url] of prose.matchAll(/\]\((<[^>]+>|[^\s)]+)\)/g)) {
    links.push([file, url.replace(/^<|>$/g, '')]);
  }
  for (const [, url] of prose.matchAll(/<(?:img|source)\s[^>]*?\bsrc(?:set)?="([^"]+)"/g)) {
    links.push([file, url]);
  }
  const ids = [...prose.matchAll(/^#{1,6}\s+(.+)$/gm)].map(([, title]) =>
    title.toLowerCase().replace(/[^\p{L}\p{N} _-]/gu, '').trim().replaceAll(' ', '-'));
  headingIDs.set(file, new Set(ids));
}

function check(file, url) {
  let target = url;
  let base = dirname(file);
  if (url.startsWith(repo)) {
    target = url.slice(repo.length);
    base = '.';
  } else if (/^https?:\/\//.test(url)) {
    return;
  }
  count++;
  const [path, anchor] = decodeURIComponent(target).split('#');
  const name = path ? join(base, path).replace(/\/$/, '') : file;
  const entry = files.has(name) ? name : join(name, 'README.md');
  const directory = [...files].some(item => item.startsWith(name + '/'));
  if ((!files.has(entry) && !directory) || (anchor && !headingIDs.get(entry)?.has(anchor))) {
    errors.push(file + ' has a broken link to ' + url);
  }
}

for (const [file, url] of links) check(file, url);

const page = read('site/index.html');
for (const [, url] of page.matchAll(/(?:href|src|srcset|data-dark)="([^"]+)"/g)) {
  if (!url.startsWith('#')) check('site/index.html', url); // Browser tests exercise in-page navigation.
}
const example = page.match(/>(beckonctl bind [^<]+)</)?.[1];
const guide = read('swift/BindingRequests.md').replaceAll('"$ctl"', 'beckonctl');
if (!example?.endsWith(' --dry-run') || !guide.split('\n').includes(example)) {
  errors.push('The website needs a read-only binding example from swift/BindingRequests.md');
}
if (errors.length) {
  console.error(errors.join('\n'));
  process.exitCode = 1;
} else {
  console.log('Checked %d guides, %d links, JSON examples and the CLI preview.', guides.length, count);
}
