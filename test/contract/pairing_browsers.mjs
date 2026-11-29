// Opens invitation links in real browser engines for the pairing_addresses
// contract (test/contract/pairing_addresses_test.py). The engines disagree on
// some host names: Firefox checks each `xn--` label as IDNA, and Chromium and
// WebKit do not. So only the engines themselves can say a link works.
//
// It loads playwright-core from PLAYWRIGHT_MODULE, which the development shell
// sets. Chromium is CHROME or `chrome-headless-shell` on PATH. Firefox and
// WebKit come from PLAYWRIGHT_BROWSERS_PATH. An engine that cannot start is
// left out. The first line written names the engines that started and why the
// others did not, as {"engines": [...], "skipped": {engine: reason}}.
//
// Then it reads one batch per line on stdin, a JSON array of
// {"link", "page", "invitation"} cases, and writes one line per batch: for
// each case, an object from each started engine's name to null when the link
// parses as the page with the invitation in its `pair` fragment parameter,
// or to the reason it does not.
import { accessSync, constants } from 'node:fs';
import { createRequire } from 'node:module';
import { delimiter, join } from 'node:path';
import { createInterface } from 'node:readline';

const require = createRequire(import.meta.url);
const browsers = require(process.env.PLAYWRIGHT_MODULE);

function onPath(name) {
  for (const directory of (process.env.PATH ?? '').split(delimiter)) {
    const path = join(directory, name);
    try {
      accessSync(path, constants.X_OK);
      return path;
    } catch {}
  }
  return undefined;
}

const started = {};
const skipped = {};
for (const engine of ['chromium', 'firefox', 'webkit']) {
  const options =
    engine === 'chromium'
      ? {
          executablePath:
            process.env.CHROME || onPath('chrome-headless-shell') || undefined,
          args: ['--no-sandbox'],
        }
      : {};
  try {
    const browser = await browsers[engine].launch(options);
    started[engine] = { browser, page: await browser.newPage() };
  } catch (error) {
    skipped[engine] = String(error.message ?? error).split('\n')[0];
  }
}
process.stdout.write(
  JSON.stringify({ engines: Object.keys(started), skipped }) + '\n',
);

/** Runs in the engine: the reason each case's link does not work, or null. */
function opened(cases) {
  return cases.map(({ link, page, invitation }) => {
    let url;
    try {
      url = new URL(link);
    } catch (error) {
      return `the link does not parse: ${error}`;
    }
    const pair = new URLSearchParams(url.hash.slice(1)).get('pair');
    if (pair !== invitation) return `the fragment reads as ${pair}`;
    url.hash = '';
    let expected;
    try {
      expected = new URL(page);
    } catch (error) {
      return `the web address does not parse: ${error}`;
    }
    expected.hash = '';
    return url.href === expected.href ? null : `the link opens ${url.href}`;
  });
}

const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
for await (const line of input) {
  const cases = JSON.parse(line);
  const answers = cases.map(() => ({}));
  for (const [engine, { page }] of Object.entries(started)) {
    const reasons = await page.evaluate(opened, cases);
    reasons.forEach((reason, i) => (answers[i][engine] = reason));
  }
  process.stdout.write(JSON.stringify(answers) + '\n');
}
for (const { browser } of Object.values(started)) await browser.close();
