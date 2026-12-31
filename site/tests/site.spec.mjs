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

test('tour supports mouse, keyboard, zoom, all four screenshots and wrapping', async ({ page }) => {
  await page.goto('./');
  const steps = page.locator('.steps a');
  const shot = page.locator('#shot');
  const files = ['view-other-layer', 'frosted-mic-held', 'key-light-in-window', 'agent-status'];
  for (const [i, name] of files.entries()) {
    await steps.nth(i).click();
    await expect(shot).toHaveAttribute('src', new RegExp(name + '[.]webp$'));
    await expect(page.locator('#caption')).toHaveText(await steps.nth(i).locator('span').textContent());
    await shot.evaluate(img => img.decode());
  }
  await page.keyboard.press('ArrowRight');
  await expect(steps.first()).toBeFocused();
  await expect(steps.first()).toHaveAttribute('aria-current', 'step');
  await page.keyboard.press('ArrowLeft');
  await expect(steps.last()).toBeFocused();
  await expect(steps.last()).toHaveAttribute('aria-current', 'step');
  await page.locator('#zoom').click();
  await expect(page.getByRole('dialog')).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(page.getByRole('dialog')).toBeHidden();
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

test('without JavaScript the tour and setup remain accessible', async ({browser, baseURL}) => {
  const page = await browser.newPage({javaScriptEnabled: false});
  try {
    await page.goto(baseURL);
    await expect(page.locator('.steps a')).toHaveCount(4);
    await expect(page.locator('.steps a').last().locator('span')).toBeVisible();
    await expect(page.locator('#caption')).toBeHidden();
    await expect(page.locator('.copy')).toBeHidden();
    await expect(page.locator('#download a').first()).toBeVisible();
  } finally {
    await page.close();
  }
});
