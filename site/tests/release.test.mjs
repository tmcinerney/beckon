import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile, readdir, stat } from 'node:fs/promises';
import { renderInstall, swiftDownload } from '../release.mjs';

const html = await readFile(new URL('../index.html', import.meta.url), 'utf8');
const fixture = {
  tag_name: 'v0.12.0', draft: false, prerelease: false,
  assets: ['Beckon-0.12.0.zip', 'SHA256SUMS'].map(name => ({
    name, state: 'uploaded', digest: 'sha256:' + 'a'.repeat(64),
    browser_download_url: 'https://github.com/tmcinerney/beckon/releases/download/v0.12.0/' + name,
  })),
};
test('a stable Swift release gets the exact ZIP and notes', () => {
  assert.equal(swiftDownload(fixture).url, fixture.assets[0].browser_download_url);
  const page = renderInstall(html, fixture);
  assert.match(page, /Download ZIP/);
  assert.match(page, /releases\/tag\/v0\.12\.0/);
  assert.equal(page.includes('Build the Swift preview'), false);
  assert.equal(page.includes('0.5.0'), false);
});
test('old, draft, malformed and incomplete releases retain source instructions', () => {
  const [zip, sums] = fixture.assets;
  const cases = [
    {tag_name:'v0.5.0'}, {tag_name:'v0.12.0-rc1'}, {tag_name:'v01.12.0'},
    {tag_name:'v0.12.0" onclick="bad'}, {draft:true}, {prerelease:true},
    {assets:{}}, {assets:[null, zip]}, {assets:[zip]}, {assets:[sums]}, {assets:[zip, zip, sums]},
    {assets:[zip, {...sums, state:'new'}]}, {assets:[{...zip, digest: ''}, sums]},
    {assets:[{...zip, browser_download_url:'https://example.org/test'}, sums]},
  ];
  for (const data of [null, ...cases.map(item => ({...fixture, ...item}))]) {
    assert.equal(renderInstall(html, data), html);
  }
});
test('Pages artifact contains only public web files and stays within 1 MB', async () => {
  const dist = new URL('../dist/', import.meta.url);
  let bytes = 0;
  for (const file of await readdir(dist, { recursive: true })) {
    if (file === 'assets') continue;
    assert.match(file, /^(index\.html|site\.(css|js)|sitemap\.xml|assets\/[\w-]+\.(jpg|webp|png))$/);
    bytes += (await stat(new URL(file, dist))).size;
  }
  assert.ok(bytes < 1_000_000, `Site is ${bytes} bytes`);
});
