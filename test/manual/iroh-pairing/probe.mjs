// Pairs a browser with a private daemon over the public iroh relay, using the
// gateway's settings page as the computer and the same web build served as a
// static site as the paired app. Run through run.sh.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { browsers, chromiumOptions, launch } from '../browser.mjs';
import { serveSite } from '../site.mjs';

const evidence = process.env.ALBEDO_PAIRING_EVIDENCE;
const root = process.env.SITE_DIST;
// The relay adds a few seconds to every connection.
const relayWait = 45_000;
// n0's public relays, which the daemon measures for its automatic choice.
// The first invitation chooses one for real, and the probe moves through the
// other three, so it works whichever this machine reaches first.
const publicRelays = [
  'https://use1-1.relay.n0.iroh.link/',
  'https://usw1-1.relay.n0.iroh.link/',
  'https://euc1-1.relay.n0.iroh.link/',
  'https://aps1-1.relay.n0.iroh.link/',
];
// Makes the daemon's next measurement answer `relay` (run.sh).
function measureNext(relay) {
  writeFileSync(process.env.ALBEDO_PAIRING_NEAREST, relay + '\n');
}
// A relay address nothing answers at, so the computer cannot come online.
const deadRelay = 'https://relay.invalid/';

// The paths the static site served, to check the bundle loaded its WASM.
const siteRequests = [];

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
  const handle = await page.waitForFunction(
    async () => {
      const signer = localStorage.getItem('albedo.iroh.signer');
      const pending = localStorage.getItem('albedo.iroh.signer.pending');
      if (signer !== null || pending !== null) return false;
      const known = await indexedDB.databases();
      if (!known.some((db) => db.name === 'albedo.pairing')) {
        return { signer, pending, keys: [] };
      }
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
      return keys.length === 0 ? { signer, pending, keys: [] } : false;
    },
    null,
    { timeout: relayWait },
  );
  assert.deepEqual(await handle.jsonValue(), {
    signer: null,
    pending: null,
    keys: [],
  });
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
  const refresh = button(admin, 'refresh');
  await refresh.click();
  await refresh.waitFor({ timeout: relayWait });
  await admin.waitForFunction(
    () => {
      const el = [...document.querySelectorAll('button')].find(
        (b) => b.textContent?.trim() === 'refresh',
      );
      return Boolean(el && !el.disabled);
    },
    null,
    { timeout: relayWait },
  );
}
async function createInvitation(admin, name = '', timeout = relayWait) {
  const field = admin.locator('#invitation-link');
  const before = (await field.count()) ? await field.inputValue() : '';
  await admin.locator('#invitation-name').fill(name);
  await button(admin, 'create invitation').click();
  const handle = await admin.waitForFunction(
    (previous) => {
      const input = document.querySelector('#invitation-link');
      const value = input ? input.value : '';
      return value && value !== previous ? value : false;
    },
    before,
    { timeout },
  );
  return handle.jsonValue();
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

async function probe(origin) {
  const browser = await launch();
  const profilePath = join(process.env.ALBEDO_HOME, 'review-browser');
  const launchProfile = () =>
    browsers.chromium.launchPersistentContext(profilePath, {
      ...chromiumOptions,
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
    // With nothing saved or set, the first invitation measured the public
    // relays and saved the closest, which the invitation names.
    const chosen = await listing(admin);
    assert.equal(chosen.relay_source, 'automatic');
    assert.equal(chosen.measures_relay, false);
    assert.equal(invitedRelay(firstInvite), chosen.relay);
    assert.ok(publicRelays.includes(chosen.relay), chosen.relay);
    // The relay a move targets, the relay a reset measures, and the relay
    // only the computer can reach: each differs from the others and from the
    // relay in use when it is tried.
    const firstRelay = chosen.relay;
    const [otherRelay, resetRelay, hiddenRelay] = publicRelays.filter(
      (relay) => relay !== firstRelay,
    );
    step(`Chose ${chosen.relay} automatically for the first invitation.`);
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
        const prefix = 'albedo web v2 browser proof\0'.length;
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
            // The daemon ID and the TLS binding precede the hello.
            const length = prefix + 64;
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
    await card(admin, first)
      .locator('strong')
      .filter({ hasText: /^Renamed tablet$/ })
      .waitFor({ timeout: relayWait });
    assert.equal(pairedApps()[0]?.name, 'Renamed tablet');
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
    const afterHandle = await admin.waitForFunction(
      async ({ id, previous }) => {
        const response = await fetch('/api/server/iroh/browsers', {
          headers: { 'X-Albedo-Pairing': '1' },
        });
        if (!response.ok) return false;
        const body = await response.json();
        const app = body.browsers.find((b) => b.id === id);
        return app && app.last_connected_at > previous ? app : false;
      },
      { id: first, previous: before.last_connected_at },
      { timeout: relayWait },
    );
    const after = await afterHandle.jsonValue();
    assert.equal(after.name, 'Signed tablet');
    await admin.screenshot({ path: join(evidence, 'paired-settings.png') });
    await paired.screenshot({ path: join(evidence, 'reconnected-phone.png') });
    step('Reconnected after a daemon restart, which recorded the connection.');

    // A relay move from the paired page: the computer reaches the new relay
    // beside the old one, the page proves it with its key and confirms, and
    // only then is the move saved, on the computer and in the browser.
    assert.equal((await listing(admin)).relay, firstRelay);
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
    const movedHandle = await paired.waitForFunction(
      () => {
        const input = document.querySelector('#invitation-link');
        return input?.value || false;
      },
      null,
      { timeout: relayWait },
    );
    const moved = await movedHandle.jsonValue();
    assert.equal(invitedRelay(moved), otherRelay);
    assert.equal((await listing(admin)).relay, otherRelay);
    assert.deepEqual(await savedPairing(paired), {
      relay: otherRelay,
      moving: null,
    });
    await paired.keyboard.press('Escape');
    await connected(paired);
    step('A relay move from the paired page was proved, saved, and followed.');

    // A reset measures again. This measurement answers a relay other than
    // the first choice, so a daemon that restored that choice fails here.
    await goSettings(paired, 'pairing');
    await paired.waitForFunction(
      (expected) =>
        document.querySelector('#pairing-relay')?.value === expected,
      otherRelay,
      { timeout: relayWait },
    );
    measureNext(resetRelay);
    await relayField.fill('');
    const back = await createInvitation(paired, '', 120_000);
    await moveNotice(paired, 'moved').waitFor();
    const measured = await listing(admin);
    assert.deepEqual(
      [measured.relay, measured.relay_source],
      [resetRelay, 'automatic'],
    );
    assert.equal(invitedRelay(back), resetRelay);
    assert.deepEqual(await savedPairing(paired), {
      relay: resetRelay,
      moving: null,
    });
    assert.deepEqual(pairedIds(), [first]);
    step(
      'Clearing the field measured again and moved to the measured relay the same way.',
    );
    // The relay in use from here on.
    const baseRelay = resetRelay;

    // A relay the computer cannot reach changes nothing, and the field keeps
    // what was typed.
    await relayField.fill(deadRelay);
    await button(paired, 'create invitation').click();
    await moveNotice(paired, 'unchanged', 'computer').waitFor({
      timeout: 60_000,
    });
    await shots(paired, 'move-computer-unreachable');
    assert.equal(await relayField.inputValue(), deadRelay);
    assert.equal((await listing(admin)).relay, baseRelay);
    assert.equal((await savedPairing(paired)).relay, baseRelay);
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
    assert.equal((await listing(admin)).relay, baseRelay);
    assert.deepEqual(await savedPairing(paired), {
      relay: baseRelay,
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
    relays.hide(baseRelay);
    relays.cut(baseRelay);
    await moveNotice(paired, 'unchanged', 'lost').waitFor({
      timeout: 120_000,
    });
    await shots(paired, 'move-lost');
    relays.show(baseRelay);
    await refreshAdmin(paired).catch(() => {});
    await banner(paired).waitFor({ state: 'detached', timeout: 90_000 });
    assert.equal((await listing(admin)).relay, baseRelay);
    assert.deepEqual(await savedPairing(paired), {
      relay: baseRelay,
      moving: null,
    });
    step('A connection lost before the move started changed nothing.');

    // A connection lost while the computer confirms: the outcome is unknown
    // until the page reconnects, and then the browser settles on the relay
    // the computer uses. The probe cuts the connection through the new relay
    // as soon as the page shows it is confirming, which can lose the race to
    // the answer; then the move simply finishes. A near relay can confirm
    // before the probe sees the step at all. Settings are still open.
    await relayField.fill(otherRelay);
    await button(paired, 'create invitation').click();
    const reached = paired
      .locator('[data-move="confirming"], [data-move="moved"]')
      .first();
    await reached.waitFor({ timeout: 120_000 });
    if ((await reached.getAttribute('data-move')) === 'confirming') {
      relays.hide(otherRelay);
      relays.cut(otherRelay);
    }
    const endState = paired
      .locator('[data-phase="unknown"], [data-move="moved"]')
      .first();
    await endState.waitFor({ timeout: 120_000 });
    const ending =
      (await endState.getAttribute('data-phase')) === 'unknown'
        ? 'unknown'
        : 'moved';
    if (ending === 'unknown') await shots(paired, 'move-unknown');
    relays.show(otherRelay);
    const settledHandle = await paired.waitForFunction(
      async () => {
        const id = localStorage.getItem('albedo.iroh.signer');
        if (!id) return false;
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
        if (!item || item.moving) return false;
        return { relay: JSON.parse(item.host).relay, moving: null };
      },
      null,
      { timeout: 180_000 },
    );
    const settled = await settledHandle.jsonValue();
    const inUse = (await listing(admin)).relay;
    assert.equal(settled.relay, inUse);
    await banner(paired).waitFor({ state: 'detached', timeout: 90_000 });
    // The screen ends its own wait for the answer before it takes edits.
    await settingsPhase(paired, 'unknown').waitFor({
      state: 'detached',
      timeout: 120_000,
    });
    await paired
      .locator('#pairing-relay:enabled')
      .waitFor({ timeout: 120_000 });
    // Open the settings afresh, so the edits below start from the addresses
    // in use.
    await paired.keyboard.press('Escape');
    await goSettings(paired, 'pairing');
    await paired.waitForFunction(
      (expected) =>
        document.querySelector('#pairing-relay')?.value === expected,
      inUse,
      { timeout: relayWait },
    );
    step(
      `A confirmation cut off ended as ${ending}, and the browser settled on the relay in use (${inUse === otherRelay ? 'moved' : 'unchanged'}).`,
    );
    // A second reset measures again, and this time the measurement answers
    // the first choice, which differs from the relay in use either way.
    measureNext(firstRelay);
    await relayField.fill('');
    const again = await createInvitation(paired, '', 120_000);
    assert.equal(invitedRelay(again), firstRelay);
    assert.equal((await listing(admin)).relay, firstRelay);
    assert.equal((await savedPairing(paired)).relay, firstRelay);
    step('A second reset measured again and moved to that measurement.');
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
  // Serve the build as a static host would, with the rules in its _headers.
  const site = await serveSite(
    (req, res, pathname) => void siteRequests.push(pathname),
    { root },
  );
  // Nothing that fails, from starting the browser to closing it, may leave
  // the static server holding the process open.
  try {
    await probe(site.origin);
  } finally {
    site.server.close();
  }
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
