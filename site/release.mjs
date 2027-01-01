const downloads = 'https://github.com/tmcinerney/beckon/releases/download/';
const versionPattern = /^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;

// Derive links from the stable tag. Never put release notes or API-provided URLs into HTML.
export function swiftDownload(release) {
  if (release?.draft !== false || release.prerelease !== false || !Array.isArray(release.assets)) return null;
  const tag = release.tag_name;
  const match = typeof tag === 'string' && versionPattern.exec(tag);
  if (!match || (Number(match[1]) === 0 && Number(match[2]) < 12)) return null;

  const version = tag.slice(1);
  const zip = `Beckon-${version}.zip`;
  for (const name of [zip, 'SHA256SUMS']) {
    const matches = release.assets.filter(asset => asset?.name === name);
    const asset = matches[0];
    if (matches.length !== 1 || asset.state !== 'uploaded' || typeof asset.digest !== 'string' ||
        !/^sha256:[a-f0-9]{64}$/.test(asset.digest) ||
        asset.browser_download_url !== `${downloads}${tag}/${name}`) return null;
  }
  return { version, url: `${downloads}${tag}/${zip}` };
}

export function renderInstall(html, release) {
  const download = swiftDownload(release);
  if (!download) return html;
  const { version, url } = download;
  const start = html.indexOf('<div id="download">');
  const end = html.indexOf('</div>', start);
  if (start < 0 || end < 0) throw new Error('Missing install section');
  return html.slice(0, start) + `<div id="download">
          <h3>Beckon ${version} for macOS</h3>
          <p>Unzip the app and move it to Applications. Quit any earlier controller first.</p>
          <a class="button" href="${url}">Download ZIP</a>
          <a class="more" href="https://github.com/tmcinerney/beckon/releases/tag/v${version}">Release notes and checksum</a>
        ` + html.slice(end);
}
