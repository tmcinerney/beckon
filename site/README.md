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
The tests cover phone and desktop widths, keyboard navigation, accessibility,
copy fallback and a no-JavaScript visit. They check both appearances, including
switching while the screenshot viewer is open.

## Update the images

The browser chooses a light or dark screenshot to match its colour preference.
The white and black pads are two examples. The actual app follows macOS for
window colours and keeps the user's chosen shell and keycaps in both modes.

To regenerate both sets on a Mac, install Xcode and `cwebp`, then run these
commands from this directory after installing the preview dependencies above.

```sh
npm run screenshots
npm run build
npm test
```

[The capture script](screenshots.mjs) runs four offscreen Swift UI tests in
each appearance. It writes only synthetic examples to `assets/`. Check both
sets for readability and personal data before committing them. [The cover
script](cover.mjs) renders both README covers from the first example. The
static sharing card uses the light cover. Only that cover ships to Pages.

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
