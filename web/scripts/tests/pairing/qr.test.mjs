// The invitation's QR code as qr.ts draws it, checked against the QR code
// standard (ISO/IEC 18004) for generated pairing links: the drawing must be a
// whole symbol of the right size for byte mode at level M, with its quiet
// zone, finder and timing patterns, and valid format information. A phone
// camera misses a code that breaks any of these. No QR decoder is among the
// web dependencies, so decoding the drawn code back to its link is left to
// the browser probe, test/manual/iroh-pairing/qr.mjs.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/pairing/qr.ts', import.meta.url),
    'utf8',
  ),
).replace("from 'uqr'", `from '${import.meta.resolve('uqr')}'`);
const { qrCode } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

// Bytes a byte-mode symbol holds at level M, by version (ISO/IEC 18004,
// table 7).
const capacityM = [
  0, 14, 26, 42, 62, 84, 106, 122, 152, 180, 213, 251, 287, 331, 362, 412, 450,
  504, 560, 624, 666, 711, 779, 857, 911, 997, 1059, 1125, 1190, 1264, 1370,
  1452, 1538, 1628, 1722, 1809, 1911, 1989, 2099, 2213, 2331,
];
const quiet = 4;

/** The dark modules the path draws, refusing anything but unit-high runs. */
function modules({ size, path }) {
  const grid = Array.from({ length: size }, () => Array(size).fill(false));
  const run = /M(\d+) (\d+)h(\d+)v1h-(\d+)z/y;
  while (run.lastIndex < path.length) {
    const found = run.exec(path);
    assert.ok(found, `path is not a list of runs at ${run.lastIndex}`);
    const [x, y, width, back] = found.slice(1).map(Number);
    assert.equal(width, back);
    assert.ok(width > 0 && x + width <= size && y < size, 'run outside');
    for (let i = x; i < x + width; i++) {
      assert.ok(!grid[y][i], 'runs overlap');
      grid[y][i] = true;
    }
  }
  return grid;
}

// A finder pattern: a dark ring, a light ring, and a dark 3 by 3 centre.
function finder(dark, left, top) {
  for (let y = -1; y <= 7; y++)
    for (let x = -1; x <= 7; x++) {
      const ring = Math.max(Math.abs(x - 3), Math.abs(y - 3));
      // The separator around the pattern is light.
      const want = ring !== 2 && ring !== 4;
      assert.equal(dark(left + x, top + y), want, `finder at ${left},${top}`);
    }
}

// Format information is 5 data bits and 10 BCH check bits, masked.
function validFormat(word) {
  const unmasked = word ^ 0x5412;
  let check = unmasked >> 10;
  for (let i = 0; i < 10; i++) check = (check << 1) ^ ((check >> 9) * 0x537);
  return (((unmasked >> 10) << 10) | check) === unmasked
    ? unmasked >> 10
    : null;
}

function assertSymbol(code, text) {
  const bytes = new TextEncoder().encode(text).length;
  const grid = modules(code);
  const symbol = code.size - 2 * quiet;
  const version = (symbol - 17) / 4;
  assert.ok(Number.isInteger(version) && version >= 1, `size ${code.size}`);
  // The smallest symbol that holds the link, so its modules are as large as
  // the tile allows.
  assert.ok(capacityM[version] >= bytes, `version ${version} for ${bytes}`);
  assert.ok(capacityM[version - 1] < bytes, `version ${version} for ${bytes}`);

  for (let y = 0; y < code.size; y++)
    for (let x = 0; x < code.size; x++)
      if (Math.min(x, y, code.size - 1 - x, code.size - 1 - y) < quiet)
        assert.equal(grid[y][x], false, `quiet zone at ${x},${y}`);

  const dark = (x, y) => grid[quiet + y][quiet + x];
  finder(dark, 0, 0);
  finder(dark, symbol - 7, 0);
  finder(dark, 0, symbol - 7);
  for (let i = 8; i < symbol - 8; i++) {
    assert.equal(dark(i, 6), i % 2 === 0, `timing row at ${i}`);
    assert.equal(dark(6, i), i % 2 === 0, `timing column at ${i}`);
  }
  assert.ok(dark(8, symbol - 8), 'the dark module');

  // Both copies of the format information, read as the standard places them.
  let first = 0;
  let second = 0;
  const bit = (on, i) => (on ? 1 << i : 0);
  for (let i = 0; i <= 5; i++) first |= bit(dark(8, i), i);
  first |= bit(dark(8, 7), 6) | bit(dark(8, 8), 7) | bit(dark(7, 8), 8);
  for (let i = 9; i < 15; i++) first |= bit(dark(14 - i, 8), i);
  for (let i = 0; i < 8; i++) second |= bit(dark(symbol - 1 - i, 8), i);
  for (let i = 8; i < 15; i++) second |= bit(dark(8, symbol - 15 + i), i);
  assert.equal(first, second, 'format copies differ');
  const format = validFormat(first);
  assert.notEqual(format, null, 'format information fails its check');
  // The level's two bits: 00 is M.
  assert.equal(format >> 3, 0b00, 'error correction level is not M');
}

const base64url = (bytes) => Buffer.from(bytes).toString('base64url');
const label = fc.stringMatching(/^[a-z0-9]([a-z0-9-]{0,14}[a-z0-9])?$/);
const host = fc
  .array(label, { minLength: 1, maxLength: 3 })
  .map((labels) => [...labels, 'sh'].join('.'));
// A link as the pairing settings build it: the web address, then the packed
// invitation (robot-docs/web.md): version, endpoint, code, expiry, relay, and
// an optional computer name.
const link = fc
  .record({
    web: fc.oneof(
      fc.constant('https://app.albedo.sh'),
      host.map((name) => `https://${name}`),
      fc
        .tuple(host, fc.integer({ min: 1, max: 65535 }))
        .map(([name, port]) => `https://${name}:${port}/albedo`),
    ),
    keys: fc.uint8Array({ minLength: 68, maxLength: 68 }),
    relay: fc.oneof(
      fc.constant('https://use1-1.relay.n0.iroh.link/'),
      host.map((name) => `https://${name}/`),
    ),
    name: fc.stringMatching(/^([A-Za-z0-9-]{1,32})?$/),
  })
  .map(({ web, keys, relay, name }) => {
    const relayBytes = Buffer.from(relay);
    const invitation = Buffer.concat([
      Buffer.from([2]),
      keys,
      Buffer.from([relayBytes.length >> 8, relayBytes.length & 255]),
      relayBytes,
      Buffer.from([name.length]),
      Buffer.from(name),
    ]);
    return `${web}#pair=${base64url(invitation)}`;
  });

test('a pairing link draws as a whole, scannable symbol', () => {
  check(
    fc.property(link, (text) => assertSymbol(qrCode(text), text)),
    60,
  );
});

test('any text that fits draws as a whole symbol, and longer text draws none', () => {
  check(
    fc.property(
      fc.oneof(
        fc.string({ unit: 'binary', maxLength: 400 }),
        fc.integer({ min: 2300, max: 2400 }).map((n) => 'a'.repeat(n)),
      ),
      (text) => {
        const code = qrCode(text);
        if (new TextEncoder().encode(text).length > capacityM[40])
          assert.equal(code, undefined);
        else assertSymbol(code, text);
      },
    ),
    40,
  );
});
