import { defineConfig } from '@playwright/test';

const baseURL = 'http://127.0.0.1:4173/beckon/';
export default defineConfig({
  testDir: './tests',
  testMatch: '**/*.spec.mjs',
  webServer: { command: 'node tests/serve.mjs', url: baseURL, reuseExistingServer: false },
  use: { baseURL, reducedMotion: 'reduce' },
  workers: 2,
  forbidOnly: true,
  projects: ['chromium', 'webkit'].flatMap(browserName =>
    [320, 390, 820, 1440].flatMap(width =>
      ['light', 'dark'].map(colorScheme => ({
        name: `${browserName}-${width}-${colorScheme}`,
        use: {browserName, colorScheme, viewport: {width, height: width < 500 ? 844 : 960}},
      })),
    ),
  ),
});
