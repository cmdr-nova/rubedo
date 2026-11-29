// Pairs a browser with a private daemon over the public iroh relay, using the
// gateway's settings page as the computer and the same web build served as a
// static site as the paired app. Run through run.sh.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { extname, join, normalize } from 'node:path';

const require = createRequire(import.meta.url);
const { chromium } = require(
  process.env.PLAYWRIGHT_MODULE || 'playwright-core',
);
const evidence = process.env.ALBEDO_PAIRING_EVIDENCE;
const root = normalize(process.env.SITE_DIST);
// The relay adds a few seconds to every connection.
const relayWait = 45_000;
// A second public relay for the relay move made from the paired page.
const otherRelay =
  process.env.ALBEDO_PAIRING_OTHER_RELAY ??
  'https://euc1-1.relay.n0.iroh.link/';
// A third public relay, which the probe hides from the paired browser so
// that only the computer can reach it.
const hiddenRelay =
  process.env.ALBEDO_PAIRING_HIDDEN_RELAY ??
  'https://aps1-1.relay.n0.iroh.link/';
// A relay address nothing answers at, so the computer cannot come online.
const deadRelay = 'https://relay.invalid/';

// Serve web/dist as a static host would, with the rules in its _headers file.
function parseHeaders(text) {
  const rules = [];
  for (const line of text.split('\n')) {
    if (!line.trim() || line.trim().startsWith('#')) continue;
    if (!/^\s/.test(line)) rules.push({ path: line.trim(), headers: [] });
    else {
      // `! Name` drops a header that a wider pattern set.
      const [, dropped] = /^\s+! (\S+)$/.exec(line) ?? [];
      const [, name, value] = /^\s+([^:!]+):\s*(.*)$/.exec(line) ?? [];
      rules.at(-1).headers.push(dropped ? [dropped, null] : [name, value]);
    }
  }
  return rules;
}
const headerRules = parseHeaders(readFileSync(join(root, '_headers'), 'utf8'));
function headersFor(pathname) {
  const merged = new Map();
  for (const { path, headers } of headerRules) {
    const matches = path.endsWith('*')
      ? pathname.startsWith(path.slice(0, -1))
      : pathname === path;
    if (matches)
      for (const [k, v] of headers)
        if (v === null) merged.delete(k.toLowerCase());
        else merged.set(k.toLowerCase(), v);
  }
  return merged;
}
const mime = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript',
  '.mjs': 'text/javascript',
  '.css': 'text/css',
  '.wasm': 'application/wasm',
  '.json': 'application/json',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.ico': 'image/x-icon',
  '.woff2': 'font/woff2',
  '.txt': 'text/plain',
};
const siteRequests = [];
const host = createServer((req, res) => {
  const pathname = decodeURIComponent(
    new URL(req.url, 'http://localhost').pathname,
  );
  siteRequests.push(pathname);
  const file = normalize(
    join(root, pathname === '/' ? 'index.html' : pathname),
  );
  for (const [key, value] of headersFor(pathname)) res.setHeader(key, value);
  if (
    !file.startsWith(root + '/') ||
    pathname === '/_headers' ||
    !existsSync(file) ||
    !statSync(file).isFile()
  ) {
    res.writeHead(404).end();
    return;
  }
  res.setHeader(
    'Content-Type',
    mime[extname(file)] ?? 'application/octet-stream',
  );
  res.end(readFileSync(file));
});

// The shipped iroh binding, as the bundle loads it.
const binding =
  '/assets/' +
  readdirSync(join(root, 'assets')).find((name) =>
    /^albedo_iroh-[\w-]+\.js$/.test(name),
  );

function cli(...args) {
  return execFileSync(process.env.ALBEDO_CLI, args, {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  });
}
function cliStatus(...args) {
  return spawnSync(process.env.ALBEDO_CLI, args, { stdio: 'ignore' }).status;
}
// `albedo pair list`: each app's name on one line, then an indented id line.
function pairedApps() {
  const apps = [];
  let name;
  for (const line of cli('pair', 'list').split('\n')) {
    const id = /^ {2}id\s+([0-9a-f]{64})$/.exec(line);
    if (id) apps.push({ name, id: id[1] });
    else if (line && !line.startsWith(' ')) name = line;
  }
  return apps;
}
function pairedIds() {
  return pairedApps()
    .map((app) => app.id)
    .sort();
}

async function until(check, what, timeout = relayWait) {
  const deadline = Date.now() + timeout;
  let last;
  for (;;) {
    try {
      last = await check();
      if (last) return last;
    } catch (error) {
      // A page reloading under the check, or a CLI call while the daemon starts.
      last = error;
    }
    if (Date.now() > deadline)
      throw new Error(`Timed out waiting for ${what}: ${last}`);
    await new Promise((r) => setTimeout(r, 250));
  }
}

// The pairing state this browser profile holds: Web Storage and the
// keys in IndexedDB. Never creates the database, so the page's upgrade runs.
function pairingState(page) {
  return page.evaluate(async () => {
    const local = {
      signer: localStorage.getItem('albedo.iroh.signer'),
      pending: localStorage.getItem('albedo.iroh.signer.pending'),
    };
    const known = await indexedDB.databases();
    if (!known.some((db) => db.name === 'albedo.pairing'))
      return { ...local, keys: [] };
    const keys = await new Promise((resolve, reject) => {
      const open = indexedDB.open('albedo.pairing');
      open.onerror = () => reject(open.error);
      open.onsuccess = () => {
        const db = open.result;
        if (!db.objectStoreNames.contains('signers')) {
          db.close();
          resolve([]);
          return;
        }
        const all = db
          .transaction('signers')
          .objectStore('signers')
          .getAllKeys();
        all.onsuccess = () => {
          db.close();
          resolve(all.result);
        };
        all.onerror = () => {
          db.close();
          reject(all.error);
        };
      };
    });
    return { ...local, keys: [...keys].sort() };
  });
}
async function assertForgotten(page) {
  const state = await until(async () => {
    const now = await pairingState(page);
    return now.signer === null && now.pending === null && !now.keys.length
      ? now
      : false;
  }, 'the browser to hold no pairing');
  assert.deepEqual(state, { signer: null, pending: null, keys: [] });
}

const button = (page, name) => page.getByRole('button', { name, exact: true });
// The gate names its screen in data-screen, so the probe does not depend on
// the wording of headings.
const gateScreen = (page, screen) =>
  page.locator(`main.gate[data-screen="${screen}"]`);
// The paired workspace shows a status banner whenever its link is down.
const banner = (page) => page.locator('p.banner[data-link]');
async function connected(page, timeout = relayWait) {
  await button(page, 'settings').first().waitFor({ timeout });
  await page
    .locator('#pairing-heading')
    .waitFor({ state: 'detached', timeout });
  await banner(page).waitFor({ state: 'detached', timeout });
}

async function goSettings(page, title) {
  const toggle = button(page, 'settings');
  if (await toggle.count()) await toggle.first().click();
  else await page.keyboard.press('Control+,');
  const section = page
    .getByRole('navigation', { name: 'Settings sections' })
    .getByRole('button', { name: title, exact: true });
  const picker = page.getByRole('combobox', { name: 'settings section' });
  await Promise.race([
    section.waitFor({ state: 'visible' }),
    picker.waitFor({ state: 'visible' }),
  ]);
  if (await section.isVisible()) await section.click();
  else await picker.selectOption({ label: title });
}

// The gateway's own listing, for fields the CLI prints only to the minute.
function listing(admin) {
  return admin.evaluate(async () => {
    const response = await fetch('/api/server/iroh/browsers', {
      headers: { 'X-Albedo-Pairing': '1' },
    });
    if (!response.ok) throw new Error(`listing ${response.status}`);
    return response.json();
  });
}
async function refreshAdmin(admin) {
  await button(admin, 'refresh').click();
  await button(admin, 'refresh').waitFor();
  await until(
    async () => await button(admin, 'refresh').isEnabled(),
    'the pairing list to refresh',
  );
}
async function createInvitation(admin, name = '', timeout = relayWait) {
  const field = admin.locator('#invitation-link');
  const before = (await field.count()) ? await field.inputValue() : '';
  await admin.locator('#invitation-name').fill(name);
  await button(admin, 'create invitation').click();
  return until(
    async () => {
      const value = (await field.count()) ? await field.inputValue() : '';
      return value && value !== before ? value : false;
    },
    'a new invitation link',
    timeout,
  );
}
// The relay an invitation link names. The invitation holds the version, the
// endpoint ID, the code, and the expiry in 69 bytes, then the relay after its
// 2-byte length (native/iroh/src/pairing.rs).
function invitedRelay(link) {
  const encoded = new URL(link).hash.replace(/^#pair=/, '');
  const bytes = Buffer.from(encoded, 'base64url');
  return bytes.subarray(71, 71 + bytes.readUInt16BE(69)).toString();
}
const settingsPhase = (page, phase) => page.locator(`[data-phase="${phase}"]`);
const moveNotice = (page, step, why) =>
  page.locator(
    `[data-move="${step}"]` + (why === undefined ? '' : `[data-why="${why}"]`),
  );

// The saved pairing's relay and any staged move, from IndexedDB.
function savedPairing(page) {
  return page.evaluate(async () => {
    const id = localStorage.getItem('albedo.iroh.signer');
    const db = await new Promise((resolve, reject) => {
      const open = indexedDB.open('albedo.pairing', 1);
      open.onsuccess = () => resolve(open.result);
      open.onerror = () => reject(open.error);
    });
    const item = await new Promise((resolve, reject) => {
      const get = db.transaction('signers').objectStore('signers').get(id);
      get.onsuccess = () => resolve(get.result);
      get.onerror = () => reject(get.error);
    });
    db.close();
    return { relay: JSON.parse(item.host).relay, moving: item.moving ?? null };
  });
}

// Screenshots of `page` at desktop and phone width, light and dark.
async function shots(page, name) {
  const viewport = page.viewportSize();
  for (const [size, width, height] of [
    ['desktop', 1320, 950],
    ['phone', 390, 844],
  ])
    for (const colorScheme of ['light', 'dark']) {
      await page.setViewportSize({ width, height });
      await page.emulateMedia({ colorScheme });
      await page.screenshot({
        path: join(evidence, `${name}-${size}-${colorScheme}.png`),
      });
    }
  await page.setViewportSize(viewport);
  await page.emulateMedia({ colorScheme: null });
}

/**
 * Routes the page's relay WebSockets through the probe, so it can hide a
 * relay from the browser or cut the connections through one. The wasm
 * binding reaches the computer only through its relay's WebSocket.
 */
async function relayRoutes(page) {
  const hidden = new Set();
  const open = new Map();
  await page.routeWebSocket(/^wss:\/\//, (socket) => {
    const host = new URL(socket.url()).host;
    if (hidden.has(host)) {
      socket.close({ code: 1011, reason: 'hidden by the probe' });
      return;
    }
    const server = socket.connectToServer();
    const live = open.get(host) ?? new Set();
    open.set(host, live);
    const both = { socket, server };
    live.add(both);
    socket.onClose(() => live.delete(both));
    server.onClose(() => live.delete(both));
  });
  return {
    hide: (relay) => hidden.add(new URL(relay).host),
    show: (relay) => hidden.delete(new URL(relay).host),
    /**
     * Closes every open connection through `relay`. The binding reconnects
     * to a relay on its own, so a connection is lost only when the relay is
     * hidden too.
     */
    cut(relay) {
      for (const { socket, server } of open.get(new URL(relay).host) ?? []) {
        socket
          .close({ code: 1011, reason: 'cut by the probe' })
          .catch(() => {});
        server
          .close({ code: 1011, reason: 'cut by the probe' })
          .catch(() => {});
      }
    },
  };
}
const pairingStatus = (admin, state) =>
  admin.locator(`p.state[data-pairing="${state}"]`);
const card = (admin, id) =>
  admin
    .locator('li.card')
    .filter({ has: admin.locator('code', { hasText: id }) });

function step(message) {
  console.log('ok - ' + message);
}

async function probe() {
  const origin = 'http://127.0.0.1:' + host.address().port;
  const browser = await chromium.launch({
    executablePath: process.env.CHROME,
    args: ['--no-sandbox'],
  });
  const profilePath = join(process.env.ALBEDO_HOME, 'review-browser');
  const launchProfile = () =>
    chromium.launchPersistentContext(profilePath, {
      executablePath: process.env.CHROME,
      args: ['--no-sandbox'],
      viewport: { width: 390, height: 844 },
    });
  const others = [];
  async function freshPage() {
    const context = await browser.newContext({
      viewport: { width: 390, height: 844 },
    });
    others.push(context);
    return context.newPage();
  }
  let admin;
  let profile;
  let paired;
  try {
    admin = await browser.newPage({
      viewport: { width: 1320, height: 950 },
      colorScheme: 'dark',
    });
    profile = await launchProfile();
    paired = profile.pages()[0] ?? (await profile.newPage());

    // The computer: the gateway's settings, before anything is paired.
    await admin.goto(process.env.ADMIN);
    assert.equal(await admin.locator('meta[name="albedo-gateway"]').count(), 1);
    await goSettings(admin, 'pairing');
    await admin.locator('#invitation-name').waitFor();
    assert.equal(await admin.locator('li.card').count(), 0);
    assert.deepEqual(pairedIds(), []);
    await admin.locator('#pairing-web-url').fill(origin + '/');
    const firstInvite = await createInvitation(admin, 'Signed tablet');
    assert.ok(firstInvite.startsWith(origin + '/#pair='), firstInvite);
    assert.match(
      cli('pair', 'config'),
      new RegExp(`^invitation links open at\\s+${origin}/$`, 'm'),
    );
    await pairingStatus(admin, 'on').waitFor();
    assert.equal((await listing(admin)).enabled, true);
    step('Gateway settings created an invitation for the static site.');

    // The paste box on the static site, with no invitation in the address.
    const paste = await freshPage();
    await paste.goto(origin);
    assert.equal(await paste.locator('meta[name="albedo-gateway"]').count(), 0);
    await paste.locator('#pairing-heading').waitFor();
    await paste.locator('#pasted-invitation').fill(firstInvite);
    await button(paste, 'continue').click();
    await button(paste, 'pair this browser').waitFor({ timeout: relayWait });
    assert.equal(await paste.evaluate(() => location.hash), '');
    await assertForgotten(paste);
    await paste.context().close();
    step('A pasted invitation link opened the review screen.');

    // Leave the IndexedDB key and pending marker in place after a daemon
    // redeem, as when the tab loses the acknowledgement before promotion.
    await paired.addInitScript(() => {
      const write = Storage.prototype.setItem;
      Storage.prototype.setItem = function (key, value) {
        if (
          key === 'albedo.iroh.signer' &&
          sessionStorage.getItem('interrupt') === 'yes'
        ) {
          sessionStorage.removeItem('interrupt');
          throw new DOMException(
            'Test interrupted promotion',
            'QuotaExceededError',
          );
        }
        return write.call(this, key, value);
      };
    });
    const navigation = await paired.goto(firstInvite);
    // Only the response header can carry this directive, so it shows that the
    // static site's headers are in effect.
    assert.match(
      navigation.headers()['content-security-policy'],
      /frame-ancestors 'none'/,
    );
    await paired.evaluate(() => sessionStorage.setItem('interrupt', 'yes'));
    await button(paired, 'pair this browser').click();
    await button(paired, 'try again').waitFor({ timeout: relayWait });
    const interrupted = await pairingState(paired);
    assert.equal(interrupted.signer, null);
    const pending = JSON.parse(interrupted.pending);
    assert.deepEqual(Object.keys(pending).sort(), [
      'fingerprint',
      'signer',
      'target',
    ]);
    const first = pending.signer;
    assert.deepEqual(interrupted.keys, [first]);
    assert.equal(await paired.evaluate(() => location.hash), '');
    assert.deepEqual(pairedApps(), [{ name: 'Signed tablet', id: first }]);
    await paired.reload();
    await button(paired, 'open albedo').click({ timeout: relayWait });
    assert.deepEqual(await pairingState(paired), {
      signer: first,
      pending: null,
      keys: [first],
    });
    await connected(paired);
    step(
      'Recovered the committed grant from the pending key after an interrupted promotion.',
    );

    // Another browser presenting the redeemed invitation is refused.
    const late = await freshPage();
    await late.goto(firstInvite);
    await button(late, 'pair this browser').click({ timeout: relayWait });
    await gateScreen(late, 'used').waitFor({
      timeout: relayWait,
    });
    await assertForgotten(late);
    assert.deepEqual(pairedIds(), [first]);
    step(
      'A second browser with the used invitation stored no key and was not paired.',
    );

    // Copied Web Storage cannot carry the non-extractable key.
    const snippets = await paired.evaluate(() => ({
      local: { ...localStorage },
      session: { ...sessionStorage },
    }));
    const copy = await freshPage();
    await copy.goto(origin);
    await copy.evaluate(({ local, session }) => {
      for (const [key, value] of Object.entries(local))
        localStorage.setItem(key, value);
      for (const [key, value] of Object.entries(session))
        sessionStorage.setItem(key, value);
    }, snippets);
    await copy.reload();
    await gateScreen(copy, 'invalid-pairing').waitFor({
      timeout: relayWait,
    });
    assert.deepEqual((await pairingState(copy)).keys, []);
    const foreign = await freshPage();
    await foreign.goto(origin);
    await foreign.evaluate(
      (value) => localStorage.setItem('albedo.iroh.signer.pending', value),
      interrupted.pending,
    );
    await foreign.reload();
    // The recovery fails without the key, drops the pending record, and
    // returns to the setup screen with a problem.
    await foreign.locator('#pasted-invitation').waitFor({ timeout: relayWait });
    await foreign.locator('.problem[role="alert"]').waitFor({
      timeout: relayWait,
    });
    await assertForgotten(foreign);
    assert.deepEqual(pairedIds(), [first]);
    step(
      'Fresh profiles with copied active or pending Web Storage could not connect.',
    );

    const proof = await paired.evaluate(
      async ({ id, binding }) => {
        const module = await import(binding);
        await module.default();
        const db = await new Promise((resolve, reject) => {
          const req = indexedDB.open('albedo.pairing', 1);
          req.onsuccess = () => resolve(req.result);
          req.onerror = () => reject(req.error);
        });
        const item = await new Promise((resolve, reject) => {
          const req = db.transaction('signers').objectStore('signers').get(id);
          req.onsuccess = () => resolve(req.result);
          req.onerror = () => reject(req.error);
        });
        db.close();
        let exportError;
        try {
          await crypto.subtle.exportKey('pkcs8', item.key);
        } catch (e) {
          exportError = e.name;
        }
        let previous;
        const sign = async (bytes) =>
          new Uint8Array(await crypto.subtle.sign('Ed25519', item.key, bytes));
        const open = await module.connect(
          item.host,
          id,
          async (bytes) => (previous = await sign(bytes)),
        );
        const request = open.request('GET', '/server', '[]', new Uint8Array());
        const accepted = JSON.parse(await request.response()).status;
        request.free();
        open.free();
        async function refused(signer, make) {
          try {
            const client = await module.connect(item.host, signer, make);
            client.free();
            return 'accepted';
          } catch (e) {
            return e.name;
          }
        }
        const other = await crypto.subtle.generateKey('Ed25519', false, [
          'sign',
          'verify',
        ]);
        const publicKey = new Uint8Array(
          await crypto.subtle.exportKey('raw', other.publicKey),
        );
        const otherId = Array.from(publicKey, (byte) =>
          byte.toString(16).padStart(2, '0'),
        ).join('');
        const prefix = 'albedo web v1 browser proof\0'.length;
        return {
          accepted,
          exportError,
          extractable: item.key.extractable,
          replay: await refused(id, async () => previous),
          tamper: await refused(id, async (bytes) => {
            const signed = await sign(bytes);
            signed[0] ^= 1;
            return signed;
          }),
          wrongDaemon: await refused(id, async (bytes) => {
            bytes[prefix] ^= 1;
            return sign(bytes);
          }),
          wrongPurpose: await refused(id, async (bytes) => {
            // The daemon ID, challenge, and TLS binding precede the hello.
            const length = prefix + 96;
            const hello = JSON.parse(
              new TextDecoder().decode(bytes.subarray(length)),
            );
            hello.purpose = { kind: 'pair', code: 'A'.repeat(43) };
            const altered = new TextEncoder().encode(JSON.stringify(hello));
            const transcript = new Uint8Array(length + altered.length);
            transcript.set(bytes.subarray(0, length));
            transcript.set(altered, length);
            return sign(transcript);
          }),
          wrongKey: await refused(otherId, sign),
        };
      },
      { id: first, binding },
    );
    assert.equal(proof.accepted, 200);
    assert.equal(proof.exportError, 'InvalidAccessError');
    assert.equal(proof.extractable, false);
    for (const variant of [
      'replay',
      'tamper',
      'wrongDaemon',
      'wrongPurpose',
      'wrongKey',
    ])
      assert.equal(proof[variant], 'IrohGrantDenied', variant);
    step(
      'The companion accepted a fresh signature and rejected replay, tampering, wrong daemon, purpose and key. Private export failed.',
    );

    // Rename from the settings page, then from the CLI.
    await refreshAdmin(admin);
    await button(card(admin, first), 'rename').click();
    await admin.locator('#rename-browser').fill('Renamed tablet');
    await button(card(admin, first), 'save').click();
    await until(
      () => pairedApps()[0]?.name === 'Renamed tablet',
      'the CLI to list the new name',
    );
    // execFileSync throws when the CLI exits nonzero.
    cli('pair', 'rename', first, 'Signed tablet');
    await refreshAdmin(admin);
    await card(admin, first)
      .locator('strong')
      .filter({ hasText: /^Signed tablet$/ })
      .waitFor();
    assert.notEqual(cliStatus('pair', 'rename', first.slice(0, 12), 'x'), 0);
    step('Renamed the pairing in settings and with the CLI.');

    // Disabling pairing disconnects the page, which keeps its key; a new
    // invitation turns pairing back on and the page reconnects.
    cli('pair', 'disable');
    await banner(paired).waitFor({ timeout: relayWait });
    assert.equal((await listing(admin)).enabled, false);
    await refreshAdmin(admin);
    await pairingStatus(admin, 'off').waitFor();
    assert.deepEqual(await pairingState(paired), {
      signer: first,
      pending: null,
      keys: [first],
    });
    assert.deepEqual(pairedIds(), [first]);
    await createInvitation(admin);
    await pairingStatus(admin, 'on').waitFor();
    await connected(paired);
    step(
      'albedo pair disable took the page offline with its key; a new invitation reconnected it.',
    );

    // A browser restart reconnects with the saved key.
    await profile.close();
    profile = await launchProfile();
    paired = profile.pages()[0] ?? (await profile.newPage());
    const relays = await relayRoutes(paired);
    await paired.goto(origin);
    await connected(paired);
    step('Reconnected after a browser restart.');

    // A daemon restart drops the link; the page reconnects by itself.
    const before = (await listing(admin)).browsers.find((b) => b.id === first);
    cli('daemon', '--stop');
    await banner(paired).waitFor({ timeout: relayWait });
    cli('daemon');
    await connected(paired, 90_000);
    assert.deepEqual(pairedIds(), [first]);
    await admin.reload();
    await goSettings(admin, 'pairing');
    const after = await until(async () => {
      const app = (await listing(admin)).browsers.find((b) => b.id === first);
      return app.last_connected_at > before.last_connected_at ? app : false;
    }, 'the reconnection to be recorded');
    assert.equal(after.name, 'Signed tablet');
    await admin.screenshot({ path: join(evidence, 'paired-settings.png') });
    await paired.screenshot({ path: join(evidence, 'reconnected-phone.png') });
    step('Reconnected after a daemon restart, which recorded the connection.');

    // A relay move from the paired page: the computer reaches the new relay
    // beside the old one, the page proves it with its key and confirms, and
    // only then is the move saved, on the computer and in the browser.
    const firstRelay = (await listing(admin)).relay;
    const relayField = paired.locator('#pairing-relay');
    await goSettings(paired, 'pairing');
    await relayField.fill(otherRelay);
    await button(paired, 'create invitation').click();
    await moveNotice(paired, 'preparing').waitFor({ timeout: relayWait });
    assert.equal(await relayField.isDisabled(), true);
    await shots(paired, 'move-preparing');
    await moveNotice(paired, 'connecting').waitFor({ timeout: relayWait });
    // Nothing is saved until the browser has proved the new relay.
    assert.equal((await listing(admin)).relay, firstRelay);
    const staged = await savedPairing(paired);
    assert.equal(staged.relay, firstRelay);
    assert.equal(staged.moving.relay, otherRelay);
    await shots(paired, 'move-connecting');
    await moveNotice(paired, 'moved').waitFor({ timeout: 120_000 });
    await shots(paired, 'move-moved');
    const moved = await until(async () => {
      const link = await paired.locator('#invitation-link').inputValue();
      return link || false;
    }, 'the invitation through the new relay');
    assert.equal(invitedRelay(moved), otherRelay);
    assert.equal((await listing(admin)).relay, otherRelay);
    assert.deepEqual(await savedPairing(paired), {
      relay: otherRelay,
      moving: null,
    });
    await paired.keyboard.press('Escape');
    await connected(paired);
    step('A relay move from the paired page was proved, saved, and followed.');

    // And back to the default relay.
    await goSettings(paired, 'pairing');
    await until(
      async () => (await relayField.inputValue()) === otherRelay,
      'the form to show the new relay',
    );
    await relayField.fill('');
    const back = await createInvitation(paired, '', 120_000);
    await moveNotice(paired, 'moved').waitFor();
    assert.equal(invitedRelay(back), firstRelay);
    assert.equal((await listing(admin)).relay, firstRelay);
    assert.deepEqual(await savedPairing(paired), {
      relay: firstRelay,
      moving: null,
    });
    assert.deepEqual(pairedIds(), [first]);
    step('It moved back to the default relay the same way.');

    // A relay the computer cannot reach changes nothing, and the field keeps
    // what was typed.
    await relayField.fill(deadRelay);
    await button(paired, 'create invitation').click();
    await moveNotice(paired, 'unchanged', 'computer').waitFor({
      timeout: 60_000,
    });
    await shots(paired, 'move-computer-unreachable');
    assert.equal(await relayField.inputValue(), deadRelay);
    assert.equal((await listing(admin)).relay, firstRelay);
    assert.equal((await savedPairing(paired)).relay, firstRelay);
    step('A relay the computer could not reach changed nothing.');

    // A relay only the computer can reach: the browser cannot prove it, the
    // computer drops the move, and the old connection carries on.
    relays.hide(hiddenRelay);
    await relayField.fill(hiddenRelay);
    await button(paired, 'create invitation').click();
    await moveNotice(paired, 'connecting').waitFor({ timeout: relayWait });
    assert.equal((await savedPairing(paired)).moving.relay, hiddenRelay);
    await moveNotice(paired, 'unchanged', 'browser').waitFor({
      timeout: 120_000,
    });
    await shots(paired, 'move-browser-unreachable');
    assert.equal((await listing(admin)).relay, firstRelay);
    assert.deepEqual(await savedPairing(paired), {
      relay: firstRelay,
      moving: null,
    });
    // The old connection still answers: the listing reads through it.
    await refreshAdmin(paired);
    assert.equal(await banner(paired).count(), 0);
    step(
      'A relay the browser could not reach left the old connection in use and nothing saved.',
    );

    // A connection lost while the computer starts on the new relay: nothing
    // was staged, the computer drops the move, and the page reconnects.
    relays.show(hiddenRelay);
    await button(paired, 'create invitation').click();
    await moveNotice(paired, 'preparing').waitFor({ timeout: relayWait });
    relays.hide(firstRelay);
    relays.cut(firstRelay);
    await moveNotice(paired, 'unchanged', 'lost').waitFor({
      timeout: 120_000,
    });
    await shots(paired, 'move-lost');
    relays.show(firstRelay);
    await refreshAdmin(paired).catch(() => {});
    await until(
      async () => (await banner(paired).count()) === 0,
      'the page to reconnect',
      90_000,
    );
    assert.equal((await listing(admin)).relay, firstRelay);
    assert.deepEqual(await savedPairing(paired), {
      relay: firstRelay,
      moving: null,
    });
    step('A connection lost before the move started changed nothing.');

    // A connection lost while the computer confirms: the outcome is unknown
    // until the page reconnects, and then the browser settles on the relay
    // the computer uses. The probe cuts the connection through the new relay
    // as soon as the page shows it is confirming, which can lose the race to
    // the answer; then the move simply finishes. Settings are still open.
    await relayField.fill(otherRelay);
    await button(paired, 'create invitation').click();
    await moveNotice(paired, 'confirming').waitFor({ timeout: 120_000 });
    relays.hide(otherRelay);
    relays.cut(otherRelay);
    const ending = await until(
      async () =>
        ((await settingsPhase(paired, 'unknown').count()) && 'unknown') ||
        ((await moveNotice(paired, 'moved').count()) && 'moved'),
      'the confirmation to end',
      120_000,
    );
    if (ending === 'unknown') await shots(paired, 'move-unknown');
    relays.show(otherRelay);
    const settled = await until(
      async () => {
        const saved = await savedPairing(paired);
        return saved.moving === null ? saved : false;
      },
      'the browser to settle the move',
      180_000,
    );
    const inUse = (await listing(admin)).relay;
    assert.equal(settled.relay, inUse);
    await until(
      async () => (await banner(paired).count()) === 0,
      'the page to reconnect',
      90_000,
    );
    // The screen ends its own wait for the answer before it takes edits.
    await until(
      async () =>
        (await settingsPhase(paired, 'unknown').count()) === 0 &&
        (await relayField.isEnabled()),
      'the settings to end their wait',
      120_000,
    );
    // Open the settings afresh, so the edits below start from the addresses
    // in use.
    await paired.keyboard.press('Escape');
    await goSettings(paired, 'pairing');
    await until(
      async () => (await relayField.inputValue()) === inUse,
      'the settings to show the relay in use',
    );
    step(
      `A confirmation cut off ended as ${ending}, and the browser settled on the relay in use (${inUse === otherRelay ? 'moved' : 'unchanged'}).`,
    );
    if (inUse !== firstRelay) {
      await relayField.fill('');
      await createInvitation(paired, '', 120_000);
      assert.equal((await listing(admin)).relay, firstRelay);
    }
    await paired.keyboard.press('Escape');
    await connected(paired);
    await goSettings(paired, 'pairing');

    // Disabling from the paired page delivers the answer before the
    // connection closes, keeps the key, and reconnects once the computer
    // turns pairing back on.
    await button(paired, 'disable').click();
    await button(paired, 'disable pairing').click();
    await settingsPhase(paired, 'paused').waitFor({ timeout: relayWait });
    await paired.screenshot({ path: join(evidence, 'paused-phone.png') });
    assert.equal((await listing(admin)).enabled, false);
    assert.deepEqual((await pairingState(paired)).keys, [first]);
    await refreshAdmin(admin);
    await createInvitation(admin);
    await settingsPhase(paired, 'paused').waitFor({
      state: 'detached',
      timeout: 120_000,
    });
    await pairingStatus(paired, 'on').waitFor({ timeout: relayWait });
    await paired.keyboard.press('Escape');
    await connected(paired);
    step(
      'Disabling from the paired page reached it, and it came back when the computer turned pairing on.',
    );

    // Pairing again while paired replaces the browser's key. The daemon keeps
    // an open invitation in memory, so the restart dropped the last one.
    const secondInvite = await createInvitation(admin, 'Second tablet');
    await paired.goto('about:blank');
    await paired.goto(secondInvite);
    await button(paired, 'pair this browser').click({ timeout: relayWait });
    await button(paired, 'open albedo').waitFor({ timeout: relayWait });
    const replacing = await pairingState(paired);
    const second = replacing.signer;
    assert.notEqual(second, first);
    assert.deepEqual(replacing.keys, [second]);
    assert.equal(replacing.pending, null);
    await button(paired, 'open albedo').click();
    await connected(paired);
    assert.deepEqual(pairedIds(), [first, second].sort());
    cli('pair', 'revoke', first);
    assert.deepEqual(pairedIds(), [second]);
    await connected(paired);
    step('Pairing again replaced the browser key and kept the old app listed.');

    // Removal in settings cuts the live connection, and the page forgets
    // its key by itself.
    await refreshAdmin(admin);
    await button(card(admin, second), 'remove').click();
    // The confirmation adds a second `remove` beside `cancel`.
    await button(card(admin, second), 'cancel').waitFor();
    await button(card(admin, second), 'remove').last().click();
    await gateScreen(paired, 'revoked').waitFor({
      timeout: relayWait,
    });
    await assertForgotten(paired);
    assert.deepEqual(pairedIds(), []);
    await card(admin, second).waitFor({ state: 'detached' });
    assert.ok(
      siteRequests.some(
        (path) => path.startsWith('/assets/') && path.endsWith('.wasm'),
      ),
    );
    step('Removal closed the live connection and the page forgot its key.');

    // The removed browser cannot reconnect or reuse its invitation.
    await paired.reload();
    await paired.locator('#pasted-invitation').waitFor();
    assert.equal(await button(paired, 'reconnect').count(), 0);
    await paired.goto('about:blank');
    await paired.goto(secondInvite);
    await button(paired, 'pair this browser').click({ timeout: relayWait });
    // Revoking a pairing leaves its redeemed invitation open, so the new key
    // presents a live code that another signer used.
    await gateScreen(paired, 'used').waitFor({
      timeout: relayWait,
    });
    assert.equal(await button(paired, 'open albedo').count(), 0);
    await assertForgotten(paired);
    assert.deepEqual(pairedIds(), []);
    step(
      'The removed browser could not reconnect or pair again with its old invitation.',
    );

    // Pair the same browser again through the paste box, then forget the
    // pairing from the paired settings page.
    await button(paired, 'back').click();
    const thirdInvite = await createInvitation(admin, 'Third tablet');
    await paired.locator('#pasted-invitation').fill(thirdInvite);
    await button(paired, 'continue').click();
    await button(paired, 'pair this browser').click({ timeout: relayWait });
    await button(paired, 'open albedo').click({ timeout: relayWait });
    await connected(paired);
    const third = (await pairingState(paired)).signer;
    assert.deepEqual(pairedApps(), [{ name: 'Third tablet', id: third }]);
    await goSettings(paired, 'connection');
    await button(paired, 'forget this pairing').click();
    await button(paired, 'forget pairing').click();
    await paired.locator('#pasted-invitation').waitFor({ timeout: relayWait });
    await assertForgotten(paired);
    assert.deepEqual(pairedIds(), [third]);
    cli('pair', 'revoke', third);
    assert.deepEqual(pairedIds(), []);
    step(
      'Forgetting in settings deleted the key and left the pairing on the computer until revoked.',
    );
  } catch (error) {
    for (const [name, page] of [
      ['admin', admin],
      ['paired', paired],
    ])
      await page
        ?.screenshot({ path: join(evidence, `failure-${name}.png`) })
        .catch(() => {});
    throw error;
  } finally {
    for (const context of others) await context.close().catch(() => {});
    await profile?.close().catch(() => {});
    await browser.close();
  }
}

(async () => {
  await new Promise((r) => host.listen(0, '127.0.0.1', r));
  // Nothing that fails, from starting the browser to closing it, may leave
  // the static server holding the process open.
  try {
    await probe();
  } finally {
    host.close();
  }
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
