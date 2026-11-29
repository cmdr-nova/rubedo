// Starts the web client the way a paired browser does, in headless Chrome with
// real site storage and Web Locks. fake-iroh/ stands in for the pairing
// bindings, so no daemon or relay runs: pairing always succeeds and the
// workspace shows only what the browser saved. Run it from the repository root
// in the Nix development shell:
//
//   CHROME=$(command -v chrome-headless-shell) node test/manual/paired-startup/probe.mjs
//
// It builds web/ into a temporary folder with ALBEDO_IROH_WEB set to fake-iroh/.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { launch } from '../browser.mjs';
import { serveSite } from '../site.mjs';

const web = join(import.meta.dirname, '../../../web');
const wait = 20_000;

// The page `albedo web` serves carries this mark (cli/internal/webui).
const gatewayMark = '<meta name="albedo-gateway" content="1" />';

// Serves the build, without its _headers, as a plain static host does or, with
// `gateway`, as `albedo web` does. Each server is its own origin, so its pages
// keep their own storage.
async function serve(gateway) {
  const { server, origin } = await serveSite(undefined, {
    root: dist,
    headers: false,
    head: gateway ? gatewayMark : '',
  });
  servers.push(server);
  return origin;
}

// Setup runs in a hook, after cleanup is registered: a failed build or browser
// launch still leaves nothing behind. Node skips cleanup hooks when the
// module's own code throws.
let dist;
let browser;
let origin;
let gatewayOrigin;
const servers = [];
test.after(async () => {
  await browser?.close();
  for (const server of servers) server.close();
  if (dist) rmSync(dist, { recursive: true, force: true });
});

test.before(async () => {
  dist = mkdtempSync(join(tmpdir(), 'albedo-paired-startup-'));
  execFileSync(
    'npx',
    ['vite', 'build', '--outDir', dist, '--emptyOutDir', '--logLevel', 'error'],
    {
      cwd: web,
      stdio: ['ignore', 'ignore', 'inherit'],
      env: {
        ...process.env,
        ALBEDO_IROH_WEB: join(import.meta.dirname, 'fake-iroh'),
      },
    },
  );
  origin = await serve(false);
  gatewayOrigin = await serve(true);
  browser = await launch();
});

const gate = (page) => page.locator('main.gate');
const screen = (page) => gate(page).getAttribute('data-screen');

async function pairAndOpen(page) {
  await page.goto(`${origin}/#pair=home`);
  await page
    .getByRole('button', { name: 'pair this browser' })
    .click({ timeout: wait });
  await page
    .getByRole('button', { name: 'open albedo' })
    .click({ timeout: wait });
  await gate(page).waitFor({ state: 'detached', timeout: wait });
}

function saved(page) {
  return page.evaluate(() => {
    const boards = JSON.parse(localStorage.getItem('albedo.boards.v1'));
    const board = JSON.parse(
      localStorage.getItem(`albedo.board.v3:${boards.entries[0].id}`),
    );
    return { boards, board };
  });
}

test('a tab that waited for the connection keeps what the first tab saved', async () => {
  const context = await browser.newContext({
    viewport: { width: 1300, height: 850 },
  });
  const first = await context.newPage();
  await pairAndOpen(first);

  const second = await context.newPage();
  // Every board key this tab writes, and whether its workspace was showing.
  await second.addInitScript(() => {
    const writes = (window.boardWrites = []);
    for (const name of ['setItem', 'removeItem']) {
      const original = Storage.prototype[name];
      Storage.prototype[name] = function (key, ...rest) {
        if (this === localStorage && key.startsWith('albedo.board'))
          writes.push({ key, gate: !!document.querySelector('main.gate') });
        return original.call(this, key, ...rest);
      };
    }
  });
  await second.goto(origin);
  await second
    .locator('main.gate[data-screen="waiting"]')
    .waitFor({ timeout: wait });

  // Rename the board and leave a note on it in the first tab.
  await first.locator('[role="tab"]').first().dblclick();
  await first.keyboard.press('ControlOrMeta+a');
  await first.keyboard.type('renamed');
  await first.keyboard.press('Enter');
  await first.mouse.dblclick(700, 250);
  await first.waitForFunction(() => {
    const boards = JSON.parse(localStorage.getItem('albedo.boards.v1'));
    const board = JSON.parse(
      localStorage.getItem(`albedo.board.v3:${boards.entries[0].id}`),
    );
    return (
      boards.entries[0].name === 'renamed' &&
      Object.keys(board?.windows ?? {}).length === 1
    );
  });
  const before = await saved(first);
  const note = Object.keys(before.board.windows)[0];
  assert.equal(await screen(second), 'waiting');
  assert.deepEqual(await second.evaluate(() => window.boardWrites), []);

  // The second tab takes over, zooms the same board, and adds a board.
  await first.close();
  await gate(second).waitFor({ state: 'detached', timeout: wait });
  await second.getByRole('button', { name: 'Zoom in' }).click();
  await second.waitForFunction(
    (id) =>
      JSON.parse(localStorage.getItem(`albedo.board.v3:${id}`)).root.viewport
        .zoom > 1,
    before.boards.entries[0].id,
  );
  await second.getByRole('button', { name: 'New board' }).click();
  await second.waitForFunction(
    () =>
      JSON.parse(localStorage.getItem('albedo.boards.v1')).entries.length === 2,
  );

  const after = await saved(second);
  assert.equal(after.boards.entries[0].id, before.boards.entries[0].id);
  assert.equal(after.boards.entries[0].name, 'renamed');
  assert.ok(after.board.windows[note], 'the first tab’s note survives');
  assert.ok(after.board.root.viewport.zoom > 1);
  await context.close();
});

test('blocked site storage shows its own screen and redeems nothing', async () => {
  const context = await browser.newContext();
  const page = await context.newPage();
  await page.addInitScript(() => {
    Object.defineProperty(window, 'localStorage', {
      get() {
        throw new DOMException('blocked', 'SecurityError');
      },
    });
  });
  await page.goto(`${origin}/#pair=home`);
  await page.locator('main.gate[data-screen="storage"]').waitFor({
    timeout: wait,
  });
  assert.equal(await page.evaluate(() => location.hash), '');
  // Nothing opened the invitation, let alone redeemed it.
  assert.deepEqual(await page.evaluate(() => window.fakeIroh ?? null), null);
  await context.close();
});

test('a link opened while storage is blocked waits for a retry', async () => {
  const context = await browser.newContext();
  const page = await context.newPage();
  await page.addInitScript(() => {
    window.storageBlocked = true;
    const storage = window.localStorage;
    Object.defineProperty(window, 'localStorage', {
      get() {
        if (window.storageBlocked)
          throw new DOMException('blocked', 'SecurityError');
        return storage;
      },
    });
  });
  await page.goto(`${origin}/#pair=first`);
  const blocked = page.locator('main.gate[data-screen="storage"]');
  await blocked.waitFor({ timeout: wait });

  // A later link leaves the address at once and replaces the first, but
  // nothing opens it while storage stays blocked.
  await page.evaluate(() => (location.hash = 'pair=second'));
  await page.waitForFunction(() => location.hash === '');
  assert.equal(await screen(page), 'storage');
  assert.deepEqual(await page.evaluate(() => window.fakeIroh ?? null), null);

  await page.evaluate(() => (window.storageBlocked = false));
  await page.getByRole('button', { name: 'try again' }).click();
  await page
    .locator('main.gate[data-screen="review"]')
    .waitFor({ timeout: wait });
  assert.deepEqual(await page.evaluate(() => window.fakeIroh.inspected), [
    'second',
  ]);
  await context.close();
});

test('a stale-build reload carries only the invitation still open', async () => {
  const context = await browser.newContext();
  const page = await context.newPage();
  // The address each document starts with, before startup takes the
  // invitation out of it.
  await page.addInitScript(() => {
    const seen = JSON.parse(sessionStorage.getItem('probe.addresses') ?? '[]');
    seen.push(location.hash);
    sessionStorage.setItem('probe.addresses', JSON.stringify(seen));
  });
  async function reloadForStaleBuild() {
    // Each reload stands for a new deploy. The guard that allows one reload
    // clears only once the workspace loads, which this page never reaches.
    await page.evaluate(() => {
      sessionStorage.removeItem('albedo.reloaded');
      dispatchEvent(new Event('vite:preloadError'));
    });
    await page.waitForFunction(
      () => JSON.parse(sessionStorage.getItem('probe.addresses')).length > 0,
    );
    await page.waitForLoadState('load');
    const seen = await page.evaluate(() =>
      JSON.parse(sessionStorage.getItem('probe.addresses')),
    );
    await page.evaluate(() => sessionStorage.removeItem('probe.addresses'));
    return seen;
  }
  const review = () =>
    page.locator('main.gate[data-screen="review"]').waitFor({ timeout: wait });
  const inspected = () => page.evaluate(() => window.fakeIroh.inspected.at(-1));

  await page.goto(`${origin}/#pair=first`);
  await review();
  await page.evaluate(() => sessionStorage.removeItem('probe.addresses'));
  assert.deepEqual(await reloadForStaleBuild(), ['#pair=first']);

  // A later link replaces the one on screen.
  await review();
  await page.evaluate(() => (location.hash = 'pair=second'));
  await page.waitForFunction(
    () => window.fakeIroh.inspected.at(-1) === 'second',
  );
  await review();
  assert.equal(await inspected(), 'second');
  assert.deepEqual(await reloadForStaleBuild(), ['#pair=second']);

  // Cancelling drops it.
  await review();
  await page.getByRole('button', { name: 'cancel' }).click();
  await page.locator('main.gate[data-screen="setup"]').waitFor();
  assert.deepEqual(await reloadForStaleBuild(), ['']);

  // So does using it.
  await page.evaluate(() => (location.hash = 'pair=third'));
  await review();
  await page.getByRole('button', { name: 'pair this browser' }).click();
  await page.locator('main.gate[data-screen="success"]').waitFor();
  assert.deepEqual(await reloadForStaleBuild(), ['']);
  await context.close();
});

// Each document this page starts, counted in session storage, which a reload
// keeps.
async function countStarts(page) {
  await page.addInitScript(() => {
    const starts = Number(sessionStorage.getItem('probe.starts') ?? 0);
    sessionStorage.setItem('probe.starts', String(starts + 1));
  });
  return () =>
    page.evaluate(() => Number(sessionStorage.getItem('probe.starts')));
}

// Answers 404 for a chunk until the returned function puts it back.
async function missing(page, chunk) {
  const pattern = new RegExp(`/assets/${chunk}-[^/]+\\.js$`);
  const refuse = (route) => route.fulfill({ status: 404 });
  await page.route(pattern, refuse);
  return () => page.unroute(pattern, refuse);
}

const startupError = (page) =>
  page.locator('main.startup[data-screen="startup-error"]');

// After one reload the page shows the startup error and stays there. A page
// that kept reloading would count more starts, and the wait shows a further
// reload has time to begin: the first one followed the failure at once.
async function settlesOnError(page, starts) {
  await startupError(page).waitFor({ timeout: wait });
  await page.waitForTimeout(1000);
  assert.equal(await starts(), 2);
  await startupError(page).waitFor({ timeout: wait });
}

async function retryLoads(page, workspace) {
  await page.getByRole('button', { name: 'try again' }).click();
  await workspace.waitFor({ timeout: wait });
  assert.equal(await startupError(page).count(), 0);
  // The workspace loaded, so a later stale build may reload again.
  assert.equal(
    await page.evaluate(() => sessionStorage.getItem('albedo.reloaded')),
    null,
  );
}

test('a paired page whose workspace keeps failing reloads once, then shows an error', async () => {
  const context = await browser.newContext();
  const page = await context.newPage();
  const starts = await countStarts(page);
  const restore = await missing(page, 'App');
  await page.goto(`${origin}/#pair=home`);
  await page
    .getByRole('button', { name: 'pair this browser' })
    .click({ timeout: wait });
  await page
    .getByRole('button', { name: 'open albedo' })
    .click({ timeout: wait });
  await settlesOnError(page, starts);
  // The pairing gate loaded after the reload; the workspace guard stayed.
  assert.equal(
    await page.evaluate(() => sessionStorage.getItem('albedo.reloaded')),
    'app',
  );
  await restore();
  await retryLoads(page, page.locator('[role="tab"]').first());
  await context.close();
});

test('a gateway page whose workspace keeps failing reloads once, then shows an error', async () => {
  const context = await browser.newContext();
  const page = await context.newPage();
  const starts = await countStarts(page);
  const restore = await missing(page, 'App');
  await page.goto(gatewayOrigin);
  await settlesOnError(page, starts);
  await restore();
  await retryLoads(page, page.locator('[role="tab"]').first());
  await context.close();
});

test('a missing popout chunk leaves the gateway workspace alone', async () => {
  const context = await browser.newContext();
  const page = await context.newPage();
  const starts = await countStarts(page);
  await missing(page, 'Popout');
  await page.goto(gatewayOrigin);
  await page.locator('[role="tab"]').first().waitFor({ timeout: wait });
  assert.equal(await starts(), 1);
  assert.equal(await startupError(page).count(), 0);
  await context.close();
});

test('a computer of another protocol explains itself after one reload', async () => {
  const context = await browser.newContext();
  const page = await context.newPage();
  await pairAndOpen(page);
  const starts = await countStarts(page);
  // The computer is updated to a build whose sign-in protocol differs.
  await page.evaluate(() => sessionStorage.setItem('probe.protocol', 'other'));
  await page.reload();
  await page
    .locator('main.gate[data-screen="connecting"][data-link="other-version"]')
    .waitFor({ timeout: wait });
  // The reload this page asked for, and the one for the protocol.
  assert.equal(await starts(), 2);
  // It stays through the retries, and clears once a connection succeeds.
  await page.waitForTimeout(1_500);
  assert.equal(await gate(page).getAttribute('data-link'), 'other-version');
  await page.evaluate(() => sessionStorage.removeItem('probe.protocol'));
  await page.getByRole('button', { name: 'try now' }).click();
  await gate(page).waitFor({ state: 'detached', timeout: wait });
  assert.equal(await starts(), 2);
  await context.close();
});

test('a computer of another API version shows a notice until dismissed', async () => {
  const context = await browser.newContext({
    viewport: { width: 1300, height: 850 },
  });
  const page = await context.newPage();
  const notice = page.locator('[data-notice="versions"]');
  await page.addInitScript(() =>
    sessionStorage.setItem('probe.api-digest', 'f'.repeat(64)),
  );
  await pairAndOpen(page);
  await notice.waitFor({ timeout: wait });
  // The workspace stays usable under the notice.
  await page.getByRole('button', { name: 'New board' }).click();
  await page.waitForFunction(
    () =>
      JSON.parse(localStorage.getItem('albedo.boards.v1')).entries.length === 2,
  );
  await notice.getByRole('button', { name: 'dismiss' }).click();
  await notice.waitFor({ state: 'detached' });
  // A dismissed pair stays dismissed after a reload, which reads again.
  await page.reload();
  await page.locator('[role="tab"]').first().waitFor({ timeout: wait });
  await page.waitForTimeout(3_000);
  assert.equal(await notice.count(), 0);
  // Another daemon build shows it again.
  await page.addInitScript(() =>
    sessionStorage.setItem('probe.api-digest', 'e'.repeat(64)),
  );
  await page.reload();
  await notice.waitFor({ timeout: wait });
  await context.close();
});
