import { copyFile, lstat, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { renderInstall } from './release.mjs';

const root = new URL('./', import.meta.url);
const dist = new URL('dist/', root);
const projectURL = 'https://tmcinerney.github.io/beckon/';
const siteURL = process.env.SITE_URL || projectURL;
const metadata = process.env.RELEASE_JSON;
const release = metadata ? JSON.parse(await readFile(metadata, 'utf8')) : null;
if (!/^https:\/\/[a-zA-Z0-9.-]+\/(?:[a-zA-Z0-9._-]+\/)*$/.test(siteURL)) {
  throw new Error('SITE_URL must be an HTTPS site root ending in /');
}

// Only these public files belong in a Pages artifact. Keep fixtures, tools and local data out.
const files = [
  'site.css', 'site.js', 'assets/beckon-icon.png', 'assets/cover.jpg',
  'assets/view-other-layer.webp', 'assets/agent-status.webp', 'assets/frosted-mic-held.webp',
  'assets/key-light-in-window.webp',
];
await rm(dist, { recursive: true, force: true });
await mkdir(new URL('assets/', dist), { recursive: true });
if (!(await lstat(new URL('assets/', root))).isDirectory()) throw new Error('Invalid assets directory');
for (const file of ['index.html', ...files]) {
  const input = new URL(file, root);
  if (!(await lstat(input)).isFile()) throw new Error(`Expected a regular file at ${file}`);
  if (file === 'index.html') {
    const html = renderInstall(await readFile(input, 'utf8'), release);
    await writeFile(new URL(file, dist), html.replaceAll(projectURL, siteURL));
  } else {
    await copyFile(input, new URL(file, dist));
  }
}
await writeFile(new URL('sitemap.xml', dist),
  `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"><url><loc>${siteURL}</loc></url></urlset>\n`);
