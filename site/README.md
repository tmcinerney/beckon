# Beckon website

The static site uses local CSS, JavaScript and images. The browser loads
no analytics, third-party fonts or live device data. The examples
and the README image use screenshots of the app with synthetic
fixtures. The [build script](build.mjs) copies an explicit list of files
into `site/dist/`.

## Local preview

With Node.js 24 and npm installed, run from the repository root.

```sh
node scripts/check-docs.mjs
cd site
npm ci --ignore-scripts
npx --no-install playwright install chromium webkit
npm run build
npm test
npm run preview
```

Open [the local preview](http://127.0.0.1:4173/beckon/). Stop the server
before rerunning the tests. Playwright starts its own server on that port.
The tests cover phone and desktop widths, keyboard navigation, the
screenshot viewer, accessibility, copy fallback and a no-JavaScript visit.

## Update the images

Use only the synthetic screenshots from the `screens/` folder printed by
`./swift/check-preview`. Inspect them before committing. Convert each
with `cwebp -q 93 -m 6 -sharp_yuv -metadata none input.png -o output.webp`.

| App fixture | File under `site/assets/` |
| --- | --- |
| `View-other-layer.png` | `view-other-layer.webp` |
| `Agent-status.png` | `agent-status.webp` |
| `Frosted-mic-held.png` | `frosted-mic-held.webp` |
| `key-light-in-window.png` | `key-light-in-window.webp` |

The opening screenshot shows an example editing layer. Run `node cover.mjs`
from this directory to render the README and social card using that same
screenshot, then build again. Check both phone and desktop widths.

## Publish

The [Website workflow](../.github/workflows/site.yml) checks changes without
deploying. For an approved deployment, select **GitHub Actions** as the
[Pages source](https://docs.github.com/en/pages/getting-started-with-github-pages/using-custom-workflows-with-github-pages).
Choose **Actions → Website → Run workflow**, select `main` and check
**Publish the tested site from main to GitHub Pages**. Only this route can
upload the tested files and deploy them to the `github-pages` environment.

The default canonical URL is `https://tmcinerney.github.io/beckon/`.
For a custom domain, configure Pages and DNS first and supply the same
HTTPS root ending in `/` in the `BECKON_SITE_URL` repository variable
(`SITE_URL` for local builds). Verify the canonical
URL, social image, project links and download after deployment.

Local builds default to source instructions. During publication the build
reads GitHub's latest public release. A download appears for a stable
Swift tag starting at `v0.12.0` with an uploaded versioned ZIP and
`SHA256SUMS` at the expected URLs, both with SHA-256 metadata. This checks
the release listing. The [release process](../swift/RELEASING.md) verifies
the bytes, signature and notarization. Rerun the workflow after publishing
a release to refresh the download.
