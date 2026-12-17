// Pasting a giant screenshot must send a fitted picture, not a 400: the
// browser's header reading and canvas sizing cannot be reached from the daemon
// tests, so they are checked here against the limits the daemon enforces.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  (
    await readFile(
      new URL('../../../src/lib/chat/attachments.ts', import.meta.url),
      'utf8',
    )
  ).replace(/^import .*;$/gm, ''),
);
const { ACCEPTED, MAX_IMAGE_BYTES, attachable, fitPicture, pictureSize } =
  await import(
    `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
  );

function pngHeader(width, height) {
  const bytes = Buffer.alloc(24);
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(bytes, 0);
  bytes.writeUInt32BE(13, 8);
  bytes.write('IHDR', 12, 'latin1');
  bytes.writeUInt32BE(width, 16);
  bytes.writeUInt32BE(height, 20);
  return bytes;
}

function jpegHeader(width, height) {
  const bytes = Buffer.alloc(16);
  Buffer.from([0xff, 0xd8, 0xff, 0xc0, 0x00, 0x11, 0x08]).copy(bytes, 0);
  bytes.writeUInt16BE(height, 7);
  bytes.writeUInt16BE(width, 9);
  return bytes;
}

// a marker may carry extra 0xff fill bytes between the start of image and it.
function paddedJPEGHeader(width, height) {
  const bytes = Buffer.alloc(18);
  Buffer.from([0xff, 0xd8, 0xff, 0xff, 0xff, 0xc0, 0x00, 0x11, 0x08]).copy(
    bytes,
    0,
  );
  bytes.writeUInt16BE(height, 9);
  bytes.writeUInt16BE(width, 11);
  return bytes;
}

function webpHeader(encoded) {
  return Buffer.from(encoded, 'base64');
}

// An encoder the tests can afford: its output is sized from the pixels and the
// quality it was asked for, so the fitting loop behaves as it would on screen.
function encoder(calls) {
  return async (picture, fit) => {
    calls.push(fit);
    const pixels = fit.width * fit.height;
    const bytes =
      fit.type === 'image/png'
        ? pixels * 4
        : Math.round(pixels * 3 * (fit.quality ?? 1));
    return new Blob([new Uint8Array(bytes)]);
  };
}

test('a picture inside every limit is handed back untouched', async () => {
  const file = new File([pngHeader(100, 50)], 'note.png', {
    type: 'image/png',
  });
  const calls = [];
  assert.equal(await fitPicture(file, encoder(calls)), file);
  assert.deepEqual(calls, [], 'a picture that fits was re-encoded');

  const padded = new File(
    [pngHeader(100, 50), Buffer.alloc(MAX_IMAGE_BYTES - 100)],
    'big-but-small.png',
    { type: 'image/png' },
  );
  assert.equal(await fitPicture(padded, encoder(calls)), padded);
});

test('a picture past the edge is drawn into a canvas under it', async () => {
  const file = new File([pngHeader(20000, 10)], 'wide.png', {
    type: 'image/png',
  });
  const calls = [];
  const fitted = await fitPicture(file, encoder(calls));
  assert.ok(fitted.size <= MAX_IMAGE_BYTES);
  assert.deepEqual(calls[0], {
    width: 16384,
    height: 8,
    type: 'image/png',
  });
});

test('a picture over the byte budget steps down until it fits', async () => {
  const file = new File(
    [pngHeader(3000, 2000), Buffer.alloc(MAX_IMAGE_BYTES + 1024)],
    'huge.png',
    { type: 'image/png' },
  );
  const calls = [];
  const fitted = await fitPicture(file, encoder(calls));
  assert.ok(fitted.size <= MAX_IMAGE_BYTES);
  const last = calls.at(-1);
  assert.equal(last.type, 'image/jpeg', 'a png that cannot fit steps to jpeg');
  assert.ok(
    last.width < 3000,
    'the dimensions shrunk when quality alone did not',
  );
  const ratio = last.width / last.height;
  assert.ok(Math.abs(ratio - 1.5) < 0.01, 'the aspect was kept');
});

test('a picture header is read the way the daemon reads it', () => {
  assert.deepEqual(pictureSize(pngHeader(1920, 1080)), {
    type: 'image/png',
    width: 1920,
    height: 1080,
  });
  assert.deepEqual(pictureSize(jpegHeader(4000, 3000)), {
    type: 'image/jpeg',
    width: 4000,
    height: 3000,
  });
  assert.deepEqual(pictureSize(paddedJPEGHeader(4000, 3000)), {
    type: 'image/jpeg',
    width: 4000,
    height: 3000,
  });
  assert.deepEqual(
    pictureSize(webpHeader('UklGRhYAAABXRUJQVlA4WAoAAAAAAAAAtwsAEwAA')),
    { type: 'image/webp', width: 3000, height: 20 },
  );
  assert.deepEqual(
    pictureSize(webpHeader('UklGRhIAAABXRUJQVlA4TAYAAAAvAMgDAAA=')),
    { type: 'image/webp', width: 2049, height: 16 },
  );
  assert.deepEqual(
    pictureSize(webpHeader('UklGRhYAAABXRUJQVlA4IAoAAAAAAACdASqABzgE')),
    { type: 'image/webp', width: 1920, height: 1080 },
  );
  assert.equal(pictureSize(Buffer.from('not an image at all')), null);
});

test('a gif is not offered as an image, so it cannot 400 on send', () => {
  assert.ok(!ACCEPTED.split(',').includes('image/gif'));
  assert.equal(attachable({ type: 'image/gif' }), false);
  assert.equal(attachable({ type: 'image/png' }), true);
});
