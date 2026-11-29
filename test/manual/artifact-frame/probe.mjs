// Loads the built artifact document (web/dist/artifact-frame.html) in headless
// Chrome the way a paired browser does: framed and sandboxed by a page that
// carries the static site's headers, with the artifact's files answered over a
// message port. No daemon runs. The page stands in for the app, and a table of
// files stands in for the daemon. Run it from the repository root in the Nix
// development shell, after `npm --prefix web run build`:
//
//   node test/manual/artifact-frame/probe.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const require = createRequire(import.meta.url);
const { chromium } = require(
  process.env.PLAYWRIGHT_MODULE ?? 'playwright-core',
);
const dist = join(import.meta.dirname, '../../../web/dist');
const bridge = readFileSync(
  join(import.meta.dirname, '../../../apps/albedo/priv/artifacts/bridge.js'),
  'utf8',
);

// The _headers rules, as a static host applies them.
const rules = [];
for (const line of readFileSync(join(dist, '_headers'), 'utf8').split('\n')) {
  if (!line.trim()) continue;
  if (!/^\s/.test(line)) rules.push({ path: line.trim(), headers: [] });
  else {
    const [, dropped] = /^\s+! (\S+)$/.exec(line) ?? [];
    const [, name, value] = /^\s+([^:!]+):\s*(.*)$/.exec(line) ?? [];
    rules.at(-1).headers.push(dropped ? [dropped, null] : [name, value]);
  }
}
function headersFor(pathname) {
  const merged = new Map();
  for (const { path, headers } of rules) {
    const matches = path.endsWith('*')
      ? pathname.startsWith(path.slice(0, -1))
      : pathname === path;
    if (!matches) continue;
    for (const [name, value] of headers)
      if (value === null) merged.delete(name.toLowerCase());
      else merged.set(name.toLowerCase(), value);
  }
  return merged;
}

const root = '/frame/art1.k3y/';
const base = root + '2/';
const boot = JSON.stringify({ id: 'art1', version: 2, base, state: {} });
// What the daemon would serve below the frame route.
const files = {
  [base + 'index.html']: [
    'text/html',
    `<!doctype html><html><head><script>window.__albedo=${boot};${bridge}</script>
<link rel="stylesheet" href="./style.css"><script src="./app.js"></script></head>
<body><img id="dot" src="img/dot.png"><a id="next" href="./two.html">two</a>
<script>
window.report = { inline: true, origin: window.origin };
try { parent.document.title; report.parent = 'readable'; } catch { report.parent = 'blocked'; }
try { indexedDB.open('x'); report.idb = 'open'; } catch { report.idb = 'blocked'; }
fetch('./data.json').then((r) => r.json()).then((data) => {
  report.data = data;
  report.external = window.external_ran === true;
  report.styled = getComputedStyle(document.body).backgroundImage.startsWith('url("blob:');
  report.image = document.getElementById('dot').naturalWidth;
  localStorage.setItem('saved', 'yes');
  setTimeout(() => parent.postMessage({ type: 'report', report }, '*'), 400);
});
</script></body></html>`,
  ],
  [base + 'two.html']: [
    'text/html',
    `<!doctype html><script>parent.postMessage({ type: 'second-page' }, '*')</script>`,
  ],
  [base + 'app.js']: ['text/javascript', 'window.external_ran = true;'],
  [base + 'style.css']: [
    'text/css',
    'body { background-image: url(img/dot.png); }',
  ],
  [base + 'data.json']: ['application/json', '{"answer":42}'],
  [base + 'img/dot.png']: [
    'image/png',
    Buffer.from(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAwS2OUAAAAABJRU5ErkJggg==',
      'base64',
    ),
  ],
};

// The app's side of the port: what ArtifactView and artifact-frame.ts do.
const app = `<!doctype html><meta charset="utf-8"><title>app</title>
<iframe id="frame" src="/artifact-frame.html"
  sandbox="allow-scripts allow-forms allow-popups allow-popups-to-escape-sandbox allow-modals allow-downloads allow-pointer-lock"></iframe>
<script src="/app-under-test.js"></script>`;
const appScript = `
localStorage.setItem('secret', 'APP-SECRET');
window.seen = { asks: [], messages: [] };
const frame = document.getElementById('frame');
addEventListener('message', async (event) => {
  if (event.source !== frame.contentWindow) return;
  seen.messages.push(event.data);
  if (event.data?.type !== 'albedo-artifact-ready') return;
  const channel = new MessageChannel();
  channel.port1.onmessage = async ({ data }) => {
    seen.asks.push(data.method + ' ' + data.path);
    const response = await fetch('/daemon' + data.path, {
      method: data.method,
      body: data.method === 'POST' ? data.body : undefined,
    });
    const body = await response.arrayBuffer();
    channel.port1.postMessage(
      { id: data.id, status: response.status, type: response.headers.get('content-type') ?? 'text/plain', body },
      [body],
    );
  };
  frame.contentWindow.postMessage(
    { type: 'albedo-artifact', page: window.page ?? ${JSON.stringify(base + 'index.html')} },
    '*',
    [channel.port2],
  );
});`;

const posted = [];
const host = createServer((req, res) => {
  const { pathname } = new URL(req.url, 'http://x');
  for (const [name, value] of headersFor(pathname)) res.setHeader(name, value);
  if (pathname.startsWith('/daemon/')) {
    const path = pathname.slice('/daemon'.length);
    if (req.method === 'POST') {
      posted.push(path);
      return res.writeHead(204).end();
    }
    const file = files[path];
    if (!file) return res.writeHead(404).end();
    return res.writeHead(200, { 'content-type': file[0] }).end(file[1]);
  }
  if (pathname === '/') {
    // The app's own page keeps the static site's policy.
    return res.writeHead(200, { 'content-type': 'text/html' }).end(app);
  }
  if (pathname === '/app-under-test.js')
    return res
      .writeHead(200, { 'content-type': 'text/javascript' })
      .end(appScript);
  if (pathname === '/artifact-frame.html')
    return res
      .writeHead(200, { 'content-type': 'text/html' })
      .end(readFileSync(join(dist, 'artifact-frame.html')));
  res.writeHead(404).end();
});

await new Promise((resolve) => host.listen(0, '127.0.0.1', resolve));
const origin = `http://127.0.0.1:${host.address().port}`;
const browser = await chromium
  .launch({ executablePath: process.env.CHROME, args: ['--no-sandbox'] })
  .catch((error) => {
    host.close();
    throw error;
  });
try {
  const page = await browser.newPage();
  const violations = [];
  page.on('console', (message) => {
    if (/Content Security Policy/.test(message.text()))
      violations.push(message.text());
  });
  await page.goto(origin + '/');
  await page.waitForFunction(
    () => window.seen.messages.some((message) => message?.type === 'report'),
    null,
    { timeout: 15_000 },
  );
  const seen = await page.evaluate(() => window.seen);
  const { report } = seen.messages.find(
    (message) => message?.type === 'report',
  );
  assert.deepEqual(violations, [], 'the site policy blocked part of the page');
  assert.equal(report.origin, 'null', 'the page has an origin of its own');
  assert.equal(
    report.parent,
    'blocked',
    "the page cannot read the app's document",
  );
  assert.equal(
    report.idb,
    'blocked',
    "the page cannot open the app's database",
  );
  assert.equal(report.inline, true);
  assert.equal(report.external, true, 'a relative script ran');
  assert.deepEqual(
    report.data,
    { answer: 42 },
    'a relative fetch was answered',
  );
  assert.equal(report.styled, true, 'a stylesheet loaded with its image');
  assert.equal(report.image, 1, 'a relative image loaded');
  assert.ok(
    seen.messages.some((message) => message?.method === 'ui/initialize'),
    'the bridge reached the app',
  );
  await page.waitForFunction(() =>
    window.seen.asks.some((ask) => ask.startsWith('POST ')),
  );
  assert.ok(
    posted.includes(base + '.albedo/state'),
    'the bridge saved state through the app',
  );
  console.log('ok - an artifact page runs sandboxed with its files and bridge');

  await page.frameLocator('#frame').locator('#next').click();
  await page.waitForFunction(() =>
    window.seen.messages.some(
      (message) => message?.type === 'albedo-artifact-open',
    ),
  );
  const opened = (await page.evaluate(() => window.seen.messages)).find(
    (message) => message?.type === 'albedo-artifact-open',
  );
  assert.equal(opened.path, base + 'two.html');
  console.log('ok - a link to another page of the artifact asks the app');

  // An entry that is not a page is left to the browser to show. A picture
  // stands in for any such file.
  const picture = await browser.newPage();
  await picture.addInitScript(
    (entry) => (window.page = entry),
    base + 'img/dot.png',
  );
  await picture.goto(origin + '/');
  const shown = picture
    .frameLocator('#frame')
    .frameLocator('iframe')
    .locator('img');
  await shown.waitFor();
  assert.equal(
    await shown.evaluate((img) => img.decode().then(() => img.naturalWidth)),
    1,
  );
  console.log('ok - an entry that is not a page is shown by the browser');

  // Opened outside a sandboxed frame, the document must do nothing.
  const alone = await browser.newPage();
  const requests = [];
  alone.on('request', (request) => requests.push(request.url()));
  await alone.goto(origin + '/artifact-frame.html');
  assert.equal(await alone.evaluate(() => window.origin), 'null');
  assert.equal(requests.length, 1);
  console.log('ok - the document alone is sandboxed by its header and idle');
} finally {
  await browser.close();
  host.close();
}
