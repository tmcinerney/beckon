import { test, expect } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';

test('loads offline under a project subpath with no broken anchors or overflow', async ({ page, baseURL }) => {
  const bad = [];
  page.on('pageerror', error => bad.push(error.message));
  page.on('response', response => { if (!response.ok()) bad.push(response.url()); });
  page.on('request', request => { if (!request.url().startsWith(baseURL)) bad.push(request.url()); });
  await page.goto('./');
  await page.evaluate(() => Promise.all([...document.images].filter(i => i.src).map(i => i.decode())));
  expect(await page.evaluate(() => [...document.querySelectorAll('a[href^="#"]')]
    .filter(a => !document.getElementById(a.hash.slice(1))).map(a => a.hash))).toEqual([]);
  await expect(page.getByRole('heading', {level: 1})).toBeVisible();
  await page.getByRole('link', {name:'Compare with Input'}).click();
  await expect(page).toHaveURL(/#input$/);
  await expect(page.locator('#input tbody tr')).toHaveCount(3);
  await page.getByRole('link', {name:'Set up Beckon'}).click();
  await expect(page).toHaveURL(/#install$/);
  await page.locator('summary').evaluateAll(items => items.forEach(item => item.click()));
  await expect(page.locator('details[open]')).toHaveCount(4);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  expect(bad).toEqual([]);
  const result = await new AxeBuilder({page}).withTags(['wcag2a','wcag2aa','wcag21a','wcag21aa','wcag22aa']).analyze();
  expect(result.violations.map(({id,nodes}) => [id,nodes.map(n => n.target)])).toEqual([]);
});

const screenshot = (name, scheme) => `/assets/${name}${scheme === 'dark' ? '-dark' : ''}.webp`;

async function expectScreenshot(locator, path) {
  await expect.poll(() => locator.evaluate(img => new URL(img.currentSrc || location.href).pathname))
    .toBe('/beckon' + path);
  await locator.evaluate(img => img.decode());
}

test('tour loads only the matching screenshots and supports keyboard, zoom and wrapping', async ({ page }, info) => {
  const scheme = info.project.use.colorScheme;
  const requests = new Set();
  page.on('request', request => {
    if (request.url().endsWith('.webp')) requests.add(new URL(request.url()).pathname);
  });
  await page.goto('./');
  const steps = page.locator('.steps a');
  const shot = page.locator('#shot');
  const files = ['view-other-layer', 'frosted-mic-held', 'key-light-in-window', 'agent-status'];
  for (const [i, name] of files.entries()) {
    await steps.nth(i).click();
    await expectScreenshot(shot, screenshot(name, scheme));
    await expect(steps.nth(i)).toHaveJSProperty('href', await shot.evaluate(img => img.currentSrc));
    await expect(page.locator('#caption')).toHaveText(await steps.nth(i).locator('span').textContent());
  }
  expect([...requests]).toEqual(files.map(name => '/beckon' + screenshot(name, scheme)));
  await page.keyboard.press('ArrowRight');
  await expect(steps.first()).toBeFocused();
  await expect(steps.first()).toHaveAttribute('aria-current', 'step');
  await page.keyboard.press('ArrowLeft');
  await expect(steps.last()).toBeFocused();
  await expect(steps.last()).toHaveAttribute('aria-current', 'step');
  await page.locator('#zoom').click();
  await expect(page.getByRole('dialog')).toBeVisible();
  await expectScreenshot(page.locator('dialog img'), screenshot('agent-status', scheme));
  await page.keyboard.press('Escape');
  await expect(page.getByRole('dialog')).toBeHidden();
  await expect(page.locator('#zoom')).toBeFocused();
});

test('appearance changes keep the selected example and open viewer in sync', async ({page}, info) => {
  await page.goto('./');
  const example = page.locator('.steps a').nth(1);
  const scheme = info.project.use.colorScheme;
  await example.click();
  await expectScreenshot(page.locator('#shot'), screenshot('frosted-mic-held', scheme));
  await page.locator('#zoom').click();
  const before = await page.locator('html').evaluate(el => getComputedStyle(el).backgroundColor);
  const next = scheme === 'light' ? 'dark' : 'light';
  await page.emulateMedia({colorScheme: next});
  await expect(page.locator('html')).not.toHaveCSS('background-color', before);
  await expect(example).toHaveAttribute('aria-current', 'step');
  const expected = screenshot('frosted-mic-held', next);
  await expectScreenshot(page.locator('#shot'), expected);
  await expectScreenshot(page.locator('dialog img'), expected);
  await expect(page.locator('#zoom')).toHaveJSProperty('href', await example.evaluate(a => a.href));
  await page.keyboard.press('Escape');
  await expect(page.locator('#zoom')).toBeFocused();
});

test('copy only previews a key assignment and has a blocked-clipboard fallback', async ({ page }) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', {value: {
      async writeText(value) {
        if (window.copied) throw new Error('No clipboard permission');
        window.copied = value;
      },
    }});
  });
  await page.goto('./');
  const copy = page.locator('.copy');
  await copy.click();
  await expect(copy).toHaveText('Copied');
  const command = 'beckonctl bind --profile 0 --layer 2 --first-free --here --dry-run';
  expect(await page.evaluate(() => window.copied)).toBe(command);
  await copy.click();
  await expect(copy).toHaveText('Select & copy');
  expect(await page.evaluate(() => getSelection().toString())).toBe(command);
});

test('without JavaScript the hero matches the system and setup remains accessible', async ({browser, baseURL}, info) => {
  const colorScheme = info.project.use.colorScheme;
  const page = await browser.newPage({javaScriptEnabled: false, colorScheme});
  try {
    await page.goto(baseURL);
    await expectScreenshot(page.locator('#shot'), screenshot('view-other-layer', colorScheme));
    await expect(page.locator('.steps a')).toHaveCount(4);
    await expect(page.locator('.steps a').last().locator('span')).toBeVisible();
    await expect(page.locator('#caption')).toBeHidden();
    await expect(page.locator('.copy')).toBeHidden();
    await expect(page.locator('#download a').first()).toBeVisible();
  } finally {
    await page.close();
  }
});
