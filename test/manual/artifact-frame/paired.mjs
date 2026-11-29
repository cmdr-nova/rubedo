// The browser half of paired_test.py, which starts it. Pairs headless Chrome
// with the daemon in ALBEDO_HOME through the static site, opens the artifact
// named ARTIFACT_TITLE, and checks what its page found.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { serveSite } from './site.mjs';

const require = createRequire(import.meta.url);
const { chromium } = require(
  process.env.PLAYWRIGHT_MODULE ?? 'playwright-core',
);
const wait = 60_000;

// SITE_ORIGIN names a server that already serves web/dist, such as the
// container image, instead of the one started here.
const { server, origin } = process.env.SITE_ORIGIN
  ? { server: { close() {} }, origin: process.env.SITE_ORIGIN }
  : await serveSite();
const browser = await chromium
  .launch({
    executablePath: process.env.CHROME || undefined,
    args: ['--no-sandbox'],
  })
  .catch((error) => {
    server.close();
    throw error;
  });
try {
  const printed = execFileSync(
    process.env.ALBEDO_CLI,
    ['pair', '--url', origin, '--name', 'artifact check'],
    { encoding: 'utf8', env: process.env },
  );
  const link = printed.split(/\s+/).find((word) => word.startsWith(origin));
  assert.ok(link, 'albedo pair printed an invitation link');

  const page = await browser.newPage({
    viewport: { width: 1400, height: 950 },
  });
  const violations = [];
  page.on('console', (message) => {
    if (/Content Security Policy/.test(message.text()))
      violations.push(message.text());
  });
  await page.goto(link);
  await page
    .getByRole('button', { name: 'pair this browser' })
    .click({ timeout: wait });
  await page
    .getByRole('button', { name: 'open albedo' })
    .click({ timeout: wait });
  await page
    .locator('#pairing-heading')
    .waitFor({ state: 'detached', timeout: wait });
  console.log('ok - paired with the daemon');

  // `a` opens the palette's list of artifacts.
  await page.locator('body').click({ position: { x: 700, y: 400 } });
  await page.keyboard.press('a');
  await page.keyboard.type(process.env.ARTIFACT_TITLE);
  await page.getByText(process.env.ARTIFACT_TITLE).first().waitFor();
  await page.keyboard.press('Enter');
  const shown = page
    .frameLocator('iframe[src="/artifact-frame.html"]')
    .locator('body[data-report]');
  await shown.waitFor({ timeout: wait });
  const report = JSON.parse(await shown.getAttribute('data-report'));
  assert.deepEqual(report, {
    origin: 'null',
    data: { answer: 42 },
    image: 1,
    later: 1,
    module: 42,
    script: true,
    styled: true,
  });
  assert.deepEqual(violations, [], 'the site policy blocked part of the page');
  if (process.env.ARTIFACT_SHOT)
    await page.screenshot({ path: process.env.ARTIFACT_SHOT });
  console.log(
    'ok - the artifact page loaded its files over the paired connection',
  );
} finally {
  await browser.close();
  server.close();
}
