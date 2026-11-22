import assert from 'node:assert/strict';
import test from 'node:test';
import { check, fc } from '../../../web/scripts/property.mjs';
import { needsHeicConversion, incomingMessage } from '../bridge.mjs';

const heifBrands = [
  'heic',
  'heix',
  'hevc',
  'hevx',
  'heim',
  'heis',
  'hevm',
  'hevs',
  'mif1',
  'msf1',
];
const brand = fc.constantFrom(...heifBrands, 'junk', 'isom', 'mp42');

test('HEIC routing reads brands inside the file type box', () => {
  check(
    fc.property(
      brand,
      brand,
      fc.array(brand),
      fc.uint8Array(),
      fc.nat(128),
      (major, version, compatible, trailer, cut) => {
        const box = Buffer.from(
          '....ftyp' + major + version + compatible.join(''),
        );
        box.writeUInt32BE(box.length);
        // HEIC-looking bytes can appear in the minor version or a later box.
        const bytes = Buffer.concat([box, Buffer.from('heic'), trailer]);
        const labels = [major, ...compatible];
        const expected = labels.some((label) => heifBrands.includes(label));
        assert.equal(
          needsHeicConversion({ mimeType: 'application/octet-stream' }, bytes),
          expected,
        );
        // Prefixes must contain a complete brand before routing to the decoder.
        const prefix = bytes.subarray(0, cut);
        const prefixBrands =
          cut >= 16
            ? [major, ...compatible.slice(0, Math.floor((cut - 16) / 4))]
            : [];
        assert.equal(
          needsHeicConversion({}, prefix),
          prefixBrands.some((label) => heifBrands.includes(label)),
        );
      },
    ),
  );
});

test('arbitrary bytes without a file type box are ignored', () => {
  check(
    fc.property(fc.uint8Array(), (data) => {
      const bytes = Buffer.from(data);
      if (bytes.toString('latin1', 4, 8) !== 'ftyp')
        assert.equal(needsHeicConversion({}, bytes), false);
    }),
  );
});

test('box length bounds the compatible brand scan', () => {
  check(
    fc.property(
      fc.boolean(),
      fc.integer({ min: 2, max: 80 }),
      fc.boolean(),
      (extended, declared, toEnd) => {
        const header = extended ? 16 : 8;
        const bytes = Buffer.alloc(header + 12);
        bytes.write('ftyp', 4);
        bytes.writeUInt32BE(extended ? 1 : toEnd ? 0 : declared);
        if (extended) bytes.writeBigUInt64BE(BigInt(declared), 8);
        bytes.write('heic', header + 8);
        assert.equal(
          needsHeicConversion({}, bytes),
          (!extended && toEnd) || declared >= bytes.length,
        );
      },
    ),
  );
});

test('brand probing stops at the bridge header budget', () => {
  check(
    fc.property(fc.integer({ min: 1016, max: 1032 }), (index) => {
      const offset = 16 + 4 * index;
      const bytes = Buffer.alloc(offset + 4);
      bytes.writeUInt32BE(bytes.length);
      bytes.write('ftyp', 4);
      bytes.write('heic', offset);
      assert.equal(needsHeicConversion({}, bytes), offset + 4 <= 4096);
    }),
  );
});

const signatures = {
  png: Buffer.from('89504e470d0a1a0a', 'hex'),
  jpeg: Buffer.from('ffd8ff', 'hex'),
  webp: Buffer.from('RIFF....WEBP'),
};

// Fuzz the transport boundary with opaque payloads. Pixel decoding belongs to
// the converter. The bridge must preserve recognized image bytes verbatim.
const attachment = fc.record({
  kind: fc.constantFrom('png', 'jpeg', 'webp', 'document', 'failed', 'motion'),
  payload: fc.uint8Array({ maxLength: 64 }),
  chunk: fc.integer({ min: 1, max: 15 }),
  hidden: fc.boolean(),
});

test(
  'Photon preserves visible photos across chunking and sibling failures',
  { skip: process.platform !== 'linux' },
  async () => {
    await check(
      fc.asyncProperty(
        fc.oneof(
          fc.array(attachment),
          fc.array(attachment, { minLength: 12, maxLength: 20 }),
        ),
        async (items) => {
          const contents = items.map(({ kind, payload }) =>
            Buffer.concat([signatures[kind] ?? Buffer.from('doc'), payload]),
          );
          const attachments = items.map(({ kind, hidden }, i) => ({
            guid: String(i),
            isHidden: hidden,
            transferState: kind === 'failed' ? 'failed' : 'finished',
            mimeType: 'application/octet-stream',
            fileName: signatures[kind]
              ? 'mislabeled.heic'
              : kind === 'motion'
                ? 'video.MOV'
                : 'upload.bin',
          }));
          const message = {
            guid: 'photo',
            itemType: 'normal',
            isFromMe: false,
            sender: { service: 'iMessage', address: 'alice' },
            content: { text: 'caption', attachments },
          };
          const client = {
            attachments: {
              downloadStream(guid) {
                assert.notEqual(items[Number(guid)].kind, 'motion');
                const bytes = contents[Number(guid)];
                const step = items[Number(guid)].chunk;
                return {
                  close() {},
                  async *[Symbol.asyncIterator]() {
                    for (let i = 0; i < bytes.length; i += step)
                      yield {
                        type: 'primaryChunk',
                        data: bytes.subarray(i, i + step),
                      };
                    yield {
                      type: 'companionChunk',
                      data: Buffer.from('motion'),
                    };
                  },
                };
              },
            },
          };
          const received = await incomingMessage(
            client,
            {
              type: 'message.received',
              chatGuid: 'chat',
              isFromMe: false,
              message,
            },
            'chat',
            'alice',
          );
          const visible = items
            .map((item, i) => ({ ...item, i }))
            .filter((item) => !item.hidden);
          const admitted = visible.slice(0, 8);
          const caption = ['caption'];
          for (const { kind } of admitted) {
            if (kind === 'failed')
              caption.push('[An image attachment could not be loaded.]');
            if (kind === 'document' || kind === 'motion')
              caption.push('[Non-image attachment omitted.]');
          }
          if (visible.length > 8)
            caption.push('[Additional attachments omitted.]');
          assert.deepEqual(received, {
            guid: 'photo',
            text: caption.join('\n'),
            images: admitted
              .filter(({ kind }) => signatures[kind])
              .map(({ i }) => contents[i].toString('base64')),
          });
        },
      ),
    );
  },
);
