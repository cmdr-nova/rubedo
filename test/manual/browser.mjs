// Loads Playwright and launches browsers for the checks under test/manual.
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);

/** playwright-core, from the development shell's PLAYWRIGHT_MODULE. */
export const browsers = require(
  process.env.PLAYWRIGHT_MODULE || 'playwright-core',
);

/** How to start Chromium: CHROME names the executable when it is set. */
export const chromiumOptions = {
  executablePath: process.env.CHROME || undefined,
  args: ['--no-sandbox'],
};

/**
 * Launches a disposable browser. `engine` is chromium (the default), firefox,
 * or webkit. The last two come from PLAYWRIGHT_BROWSERS_PATH.
 */
export function launch(engine = 'chromium') {
  return browsers[engine].launch(engine === 'chromium' ? chromiumOptions : {});
}
