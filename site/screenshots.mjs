import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

// Only these synthetic fixture windows are eligible for the tour.
const fixtures = {
  'View-other-layer': 'testViewingAnotherLayerKeepsActionsRunningUntilTheLayoutIsStale',
  'Frosted-mic-held': 'testEditingTheFittedMicChangesOnlyItsPreviewOnEveryLayer',
  'key-light-in-window': 'testAssignAndCancelStayInThePadWindow',
  'Agent-status': 'testAgentInspectorExplainsWhenPadLightsOnlyFollowPresses',
};

function pathFor(fixture, theme) {
  return `assets/${fixture.toLowerCase()}${theme === 'dark' ? '-dark' : ''}.webp`;
}

const themes = ['light', 'dark'];
export const screenshots = Object.keys(fixtures).flatMap(name => themes.map(theme => pathFor(name, theme)));

// Opt-in regeneration on macOS. The Pages build only copies inspected images.
if (import.meta.main) {
  const root = fileURLToPath(new URL('../', import.meta.url));
  const build = join(root, 'swift/.build');
  mkdirSync(build, {recursive: true});
  const out = mkdtempSync(join(build, 'site-'));
  for (const theme of themes) {
    const directory = join(out, theme);
    mkdirSync(directory);
    execFileSync('./swift/run-swift', ['test', '--filter', Object.values(fixtures).join('|')], {
      cwd: root, stdio: 'inherit',
      env: {...process.env, BECKON_FIXTURE_IMAGES: directory, BECKON_FIXTURE_THEME: theme},
    });
    for (const name of Object.keys(fixtures)) {
      const output = fileURLToPath(new URL(pathFor(name, theme), import.meta.url));
      execFileSync('cwebp', ['-quiet', '-q', '91', '-m', '6', '-sharp_yuv', '-metadata', 'none',
        join(directory, name + '.png'), '-o', output], {stdio: 'inherit'});
    }
  }
  await import('./cover.mjs');
  console.log('Inspect both sets of screenshots and covers in site/assets. Source captures in', out);
}
