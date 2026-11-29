// Scans the invitation's QR code in the gateway's pairing settings with a
// real decoder, zbarimg, and checks it reads back as exactly the link the
// pane offers to copy. It renders the pane at desktop and phone width in the
// light and dark themes, and checks each code is dark on a light tile with
// its quiet zone, fits the pane without sideways scrolling, and follows the
// invitation when it is replaced and when pairing is disabled. It then
// decodes codes the shipped encoder draws for generated links of realistic
// lengths. Run through run.sh, which owns the private daemon:
//   test/manual/iroh-pairing/run.sh test/manual/iroh-pairing/qr.mjs
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { launch } from '../browser.mjs';

const evidence = process.env.ALBEDO_PAIRING_EVIDENCE;
const dist = process.env.ALBEDO_WEB_DIST;
// The first invitation measures the public relays.
const relayWait = 45_000;

// zbarimg from PATH or ZBARIMG, else from the flake's nixpkgs.
function zbarimg() {
  if (process.env.ZBARIMG) return process.env.ZBARIMG;
  try {
    execFileSync('zbarimg', ['--version'], { stdio: 'ignore' });
    return 'zbarimg';
  } catch {
    const out = execFileSync(
      'nix',
      [
        'build',
        '--inputs-from',
        '.',
        'nixpkgs#zbar.out',
        '--no-link',
        '--print-out-paths',
      ],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] },
    );
    return join(out.trim(), 'bin', 'zbarimg');
  }
}
const decoder = zbarimg();

/** What zbarimg reads from a PNG, or null when it finds no code. */
function decode(png, name) {
  const file = join(evidence, name);
  writeFileSync(file, png);
  try {
    return execFileSync(
      decoder,
      ['--raw', '-q', '-Sdisable', '-Sqrcode.enable', file],
      {
        encoding: 'utf8',
      },
    ).replace(/\n$/, '');
  } catch (error) {
    // zbarimg exits 4 when the image holds no code it can read.
    if (error.status === 4) return null;
    throw error;
  }
}

const button = (page, name) => page.getByRole('button', { name, exact: true });

async function until(check, what, timeout = relayWait) {
  const deadline = Date.now() + timeout;
  let last;
  for (;;) {
    try {
      last = await check();
      if (last) return last;
    } catch (error) {
      last = error;
    }
    if (Date.now() > deadline)
      throw new Error(`Timed out waiting for ${what}: ${last}`);
    await new Promise((r) => setTimeout(r, 250));
  }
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

async function createInvitation(page, name) {
  const field = page.locator('#invitation-link');
  const before = (await field.count()) ? await field.inputValue() : '';
  await page.locator('#invitation-name').fill(name);
  await button(page, 'create invitation').click();
  return until(async () => {
    const value = (await field.count()) ? await field.inputValue() : '';
    return value && value !== before ? value : false;
  }, 'a new invitation link');
}

// Luminance, 0 to 255, at fractions of a PNG's width and height, read in a
// blank page's canvas.
async function luminance(scratch, png, points) {
  return scratch.evaluate(
    async ({ data, points }) => {
      const image = new Image();
      image.src = `data:image/png;base64,${data}`;
      await image.decode();
      const canvas = new OffscreenCanvas(image.width, image.height);
      const context = canvas.getContext('2d');
      context.drawImage(image, 0, 0);
      return points.map(([fx, fy]) => {
        const x = Math.min(image.width - 1, Math.floor(fx * image.width));
        const y = Math.min(image.height - 1, Math.floor(fy * image.height));
        const [r, g, b] = context.getImageData(x, y, 1, 1).data;
        return 0.2126 * r + 0.7152 * g + 0.0722 * b;
      });
    },
    { data: png.toString('base64'), points },
  );
}

// Checks the code shown in the pane against the link beside it.
async function scanPane(page, scratch, label) {
  const code = page.locator('svg.qr');
  await code.waitFor();
  await code.scrollIntoViewIfNeeded();
  const link = await page.locator('#invitation-link').inputValue();
  await page.screenshot({ path: join(evidence, `pairing-qr-${label}.png`) });

  // Nothing in the settings, from the code up, scrolls sideways, and the
  // code fits inside the settings and the window. The board behind the
  // settings window is a canvas, so it is left out.
  const overflow = await code.evaluate((svg) => {
    const settings = svg.closest('section.settings');
    const wide = [];
    for (let node = svg.parentElement; node; node = node.parentElement) {
      if (node.scrollWidth > node.clientWidth + 1)
        wide.push(`${node.tagName}.${node.className}`);
      if (node === settings) break;
    }
    const box = svg.getBoundingClientRect();
    const frame = settings.getBoundingClientRect();
    return {
      wide,
      fits:
        box.left >= frame.left &&
        box.right <= Math.min(frame.right, innerWidth),
      side: box.width,
    };
  });
  assert.deepEqual(overflow.wide, [], `${label}: sideways scrolling`);
  assert.ok(overflow.fits, `${label}: code past the edge`);

  // Exactly the code's own box: the quiet zone must come from the code.
  const png = await code.screenshot();
  const size = await code.evaluate((svg) => svg.viewBox.baseVal.width);
  const read = decode(png, `pairing-qr-${label}-code.png`);
  assert.equal(read, link, `${label}: the code reads as another link`);

  // Dark modules on a light tile: every module of the four-module quiet
  // zone is light, and the centre of the top-left finder pattern, 4 + 3.5
  // modules in, is dark.
  const at = (module) => (module + 0.5) / size;
  const band = [];
  for (let k = 0; k < 4; k++)
    for (let t = 0; t < size; t++)
      band.push(
        [at(k), at(t)],
        [at(size - 1 - k), at(t)],
        [at(t), at(k)],
        [at(t), at(size - 1 - k)],
      );
  const [finder, ...zone] = await luminance(scratch, png, [
    [at(7), at(7)],
    ...band,
  ]);
  assert.ok(Math.min(...zone) > 200, `${label}: quiet zone is not light`);
  assert.ok(finder < 60, `${label}: modules are not dark`);
  console.log(
    `${label}: read the link (${link.length} characters) from a ${Math.round(overflow.side)} px code of ${size} modules`,
  );
  return link;
}

const views = [
  { label: 'desktop-light', width: 1320, height: 950, colorScheme: 'light' },
  { label: 'desktop-dark', width: 1320, height: 950, colorScheme: 'dark' },
  { label: 'phone-light', width: 390, height: 844, colorScheme: 'light' },
  { label: 'phone-dark', width: 390, height: 844, colorScheme: 'dark' },
];

// A pairing link as the settings build it (robot-docs/web.md): the web
// address, then the packed invitation.
function generatedLink(index) {
  const host = randomBytes(1 + (index % 24))
    .toString('hex')
    .slice(0, 1 + (index % 24));
  const web =
    index % 3 ? `https://${host}.example.sh/albedo` : 'https://app.albedo.sh';
  const relay = Buffer.from(
    index % 2
      ? 'https://use1-1.relay.n0.iroh.link/'
      : `https://relay-${host}.example.sh/`,
  );
  const name = Buffer.from('qr-' + host.slice(0, index % 30));
  const invitation = Buffer.concat([
    Buffer.from([2]),
    randomBytes(68),
    Buffer.from([relay.length >> 8, relay.length & 255]),
    relay,
    Buffer.from([name.length]),
    name,
  ]);
  return `${web}#pair=${invitation.toString('base64url')}`;
}

const browser = await launch();
try {
  const page = await browser.newPage({
    viewport: { width: views[0].width, height: views[0].height },
  });
  const scratch = await browser.newPage();
  await page.goto(process.env.ADMIN);
  // Each view creates its own invitation, which replaces the one before: the
  // phone layout opens the settings anew, and an invitation lives only as
  // long as the settings that created it.
  let previous = '';
  let width = 0;
  for (const view of views) {
    await page.emulateMedia({ colorScheme: view.colorScheme });
    const name = page.locator('#invitation-name');
    if (view.width !== width) {
      // Load the page at the new width, so it starts in that layout.
      await page.setViewportSize({ width: view.width, height: view.height });
      if (width) await page.reload();
      width = view.width;
      await goSettings(page, 'pairing');
    }
    await name.waitFor();
    const link = await createInvitation(page, `qr-${view.label}`);
    assert.notEqual(link, previous);
    assert.equal(await scanPane(page, scratch, view.label), link);
    previous = link;
  }

  // Disabling pairing drops the invitation, and its code with it.
  await button(page, 'disable').click();
  await button(page, 'disable pairing').click();
  await page.locator('p.state[data-pairing="off"]').waitFor();
  assert.equal(await page.locator('#invitation-link').count(), 0);
  assert.equal(await page.locator('svg.qr').count(), 0);
  console.log('disabling pairing removed the link and its code');

  // The shipped encoder over generated links, drawn as the pane draws them.
  const chunk = readdirSync(join(dist, 'assets')).find((name) =>
    /^qr-[\w-]+\.js$/.test(name),
  );
  assert.ok(chunk, 'no QR chunk in the build');
  const { qrCode } = await import(pathToFileURL(join(dist, 'assets', chunk)));
  await scratch.setViewportSize({ width: 400, height: 400 });
  const lengths = [];
  for (let index = 0; index < 40; index++) {
    const link = generatedLink(index);
    const code = qrCode(link);
    await scratch.setContent(
      `<body style="margin:0;background:#202020"><svg class="qr" style="display:block;width:240px" viewBox="0 0 ${code.size} ${code.size}" shape-rendering="crispEdges"><rect width="${code.size}" height="${code.size}" fill="#fff"/><path d="${code.path}" fill="#000"/></svg></body>`,
    );
    const png = await scratch.locator('svg').screenshot();
    assert.equal(
      decode(png, `generated-${index}.png`),
      link,
      `generated link ${index}`,
    );
    lengths.push(link.length);
  }
  console.log(
    `decoded 40 generated links of ${Math.min(...lengths)} to ${Math.max(...lengths)} characters`,
  );
} finally {
  await browser.close();
}
