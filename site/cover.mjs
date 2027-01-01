// Render the README and sharing card from the same page and synthetic app screenshot.
import { chromium } from 'playwright';
import { fileURLToPath } from 'node:url';

const browser = await chromium.launch();
try {
  const page = await browser.newPage({ viewport: { width: 1200, height: 630 }, colorScheme: 'light' });
  await page.goto(new URL('index.html', import.meta.url).href);
  await page.evaluate(async () => {
    const hero = document.querySelector('.hero');
    const brand = document.querySelector('.brand');
    document.body.replaceChildren(hero);
    hero.querySelector('.intro').replaceChildren(brand, hero.querySelector('h1'));
    hero.querySelector('h1').textContent = 'App switching and shortcuts for the Creator Micro 2 on macOS';
    hero.querySelector('figcaption').remove();
    await hero.querySelector('#shot').decode();
  });
  await page.addStyleTag({ content: `
    .hero { width: 1080px; height: 630px; margin: auto; align-items: center; padding: 0; grid-template-columns: 37% 59%; gap: 4%; }
    .intro { padding: 0; }
    .brand { font-size: 68px; letter-spacing: -3px; margin: 0 0 22px -7px; gap: 9px; }
    .brand img { width: 80px; height: 80px; }
    h1 { font: 500 34px/1.3 -apple-system, BlinkMacSystemFont, Arial, sans-serif; color: var(--soft); margin: 0; letter-spacing: -.02em; text-wrap: pretty; }
  ` });
  for (const colorScheme of ['light', 'dark']) {
    await page.emulateMedia({ colorScheme });
    const suffix = colorScheme === 'dark' ? '-dark' : '';
    await page.waitForFunction(end => {
      const img = document.querySelector('#shot');
      return img.complete && img.naturalWidth && img.currentSrc.endsWith(end);
    }, `/view-other-layer${suffix}.webp`);
    await page.screenshot({ path: fileURLToPath(new URL(`assets/cover${suffix}.jpg`, import.meta.url)), quality: 94 });
  }
} finally {
  await browser.close();
}
