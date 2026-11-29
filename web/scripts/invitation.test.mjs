// A pasted invitation is the whole link or only the part after the #.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(new URL('../src/lib/invitation.ts', import.meta.url), 'utf8'),
);
const { pastedInvitation } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

test('reads the invitation from a pasted link or fragment', () => {
  for (const [text, expected] of [
    ['https://app.albedo.sh#pair=abc-_1', 'abc-_1'],
    ['  https://example.org/albedo/?x=1#pair=abc\n', 'abc'],
    ['#pair=abc', 'abc'],
    ['pair=abc', 'abc'],
    ['https://app.albedo.sh/?pair=abc', null],
    ['https://app.albedo.sh', null],
    ['https://app.albedo.sh#pair=', null],
    ['abc', null],
    ['', null],
  ]) {
    assert.equal(pastedInvitation(text), expected, text);
  }
});

const { check, fc } = await import('./property.mjs');
const { computerID } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);
const code = fc.stringMatching(/^[A-Za-z0-9_-]{1,80}$/);

test('any link carrying a pair fragment yields exactly its code', () => {
  check(
    fc.property(
      fc.webUrl({ withQueryParameters: true }),
      code,
      fc.constantFrom('', ' ', '\n', '\t '),
      (page, invitation, space) => {
        const link = `${space}${page}#pair=${invitation}${space}`;
        assert.equal(pastedInvitation(link), invitation);
        assert.equal(pastedInvitation(`#pair=${invitation}`), invitation);
        // The page's own query never counts as an invitation.
        assert.equal(pastedInvitation(`${page}?pair=${invitation}`), null);
      },
    ),
    300,
  );
});

test('short pasted text never throws and never yields an empty code', () => {
  check(
    fc.property(fc.string({ unit: 'grapheme', maxLength: 200 }), (text) => {
      const found = pastedInvitation(text);
      assert.ok(found === null || found.length > 0);
    }),
    500,
  );
});

test('a computer ID shows its first twelve characters in groups of four', () => {
  check(
    fc.property(fc.stringMatching(/^[0-9a-f]{0,64}$/), (id) => {
      const first = id.slice(0, 12);
      const groups = [first.slice(0, 4), first.slice(4, 8), first.slice(8)];
      assert.equal(
        computerID(id),
        groups.filter((group) => group !== '').join(' '),
      );
    }),
    300,
  );
});

const { invitationBytes, linkLength, pasteReady, takeInvitation } =
  await import(
    `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
  );
// Invitations around the bindings' limit, and filler that makes the link
// around its own limit.
const sized = fc
  .integer({ min: 1, max: 3 })
  .chain((step) =>
    fc.constantFrom(
      1,
      invitationBytes - 1,
      invitationBytes,
      invitationBytes + 1,
      invitationBytes + step * 1000,
    ),
  );
const filler = fc.oneof(
  fc.integer({ min: 0, max: 100 }),
  fc.integer({ min: linkLength - invitationBytes - 100, max: linkLength }),
  fc.constant(1_000_000),
);

test('a pasted invitation past either limit is never read', () => {
  check(
    fc.property(sized, filler, (size, padding) => {
      const invitation = 'a'.repeat(size);
      const link = `https://app.albedo.sh/${'p'.repeat(padding)}#pair=${invitation}`;
      const expected =
        link.length > linkLength + 64 || size > invitationBytes
          ? ''
          : invitation;
      assert.equal(pastedInvitation(link), expected);
    }),
    200,
  );
});

test('the paste control trims only text short enough to hold a link', () => {
  const trim = String.prototype.trim;
  // Trimming text past the limit fails the test.
  String.prototype.trim = function () {
    assert.ok(this.length <= linkLength + 64, 'trimmed oversized text');
    return trim.call(this);
  };
  try {
    check(
      fc.property(
        fc.oneof(
          fc.constantFrom('', ' ', '\n\t'),
          fc.string({ maxLength: 40 }),
        ),
        filler,
        (text, padding) => {
          const pasted = ' '.repeat(padding) + text;
          assert.equal(
            pasteReady(pasted),
            pasted.length > linkLength + 64 || trim.call(pasted) !== '',
          );
        },
      ),
      200,
    );
  } finally {
    String.prototype.trim = trim;
  }
});

test('the address loses an invitation of any size', () => {
  check(
    fc.property(sized, filler, (size, padding) => {
      const invitation = 'a'.repeat(size);
      const hash = `#pair=${invitation}&x=${'p'.repeat(padding)}`;
      const replaced = [];
      globalThis.location = { pathname: '/', search: '?q', hash };
      globalThis.history = {
        state: null,
        replaceState(_state, _title, url) {
          replaced.push(url);
          location.hash = '';
        },
      };
      const expected =
        hash.length > linkLength || size > invitationBytes ? '' : invitation;
      assert.equal(takeInvitation(), expected);
      assert.deepEqual(replaced, ['/?q']);
      assert.equal(location.hash, '');
    }),
    200,
  );
});

// albedo pair and the pairing binding read the same file
// (cli/internal/cli/web_pair_test.go, native/iroh/src/pairing.rs), so the
// three cannot drift apart.
const invitations = JSON.parse(
  await readFile(
    new URL('../../test/fixtures/pairing-invitations.json', import.meta.url),
    'utf8',
  ),
);
const { encodeInvitation, InvitationError } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

/** The field that kept `fields` from being written, or '' when none did. */
function refused(fields) {
  try {
    encodeInvitation(fields);
    return '';
  } catch (failure) {
    assert.ok(failure instanceof InvitationError, String(failure));
    return failure.field;
  }
}

test('invitations are written as the shared fixture says', () => {
  assert.ok(invitations.valid.length > 0);
  for (const { about, invitation, ...fields } of invitations.valid) {
    assert.equal(encodeInvitation(fields), invitation, about);
  }
  assert.ok(invitations.unwritable.length > 0);
  for (const { about, fields, reason } of invitations.unwritable) {
    assert.equal(refused(fields), reason, about);
  }
  // Each limit counts bytes, so a two-byte character stands at the edge.
  // The relay's edge is where the invitation reaches the reader's length:
  // 72 bytes of other fields and the name, in base64 without padding.
  const { invitation_chars, name_bytes, expires_at } = invitations.limits;
  const base = invitations.valid[0];
  const relay_bytes =
    (invitation_chars * 3) / 4 -
    72 -
    new TextEncoder().encode(base.name).length;
  const filled = (bytes, extra) =>
    'é'.repeat(Math.floor(bytes / 2)) + 'a'.repeat((bytes % 2) + extra);
  for (const extra of [0, 1]) {
    const relay = 'https://' + filled(relay_bytes - 8, extra);
    assert.equal(refused({ ...base, relay }), extra ? 'relay' : '');
    const name = filled(name_bytes, extra);
    assert.equal(refused({ ...base, name }), extra ? 'name' : '');
    const expiry = { ...base, expires_at: expires_at + extra };
    assert.equal(refused(expiry), extra ? 'expires_at' : '');
  }
  assert.equal(refused({ ...base, expires_at: 1.5 }), 'expires_at');
});

/** Decodes an invitation as the pairing binding lays it out. */
function readInvitation(text) {
  const bytes = Buffer.from(text, 'base64url');
  assert.equal(bytes.toString('base64url'), text);
  assert.equal(bytes[0], 2);
  const relayEnd = 71 + bytes.readUInt16BE(69);
  assert.equal(relayEnd + 1 + bytes[relayEnd], bytes.length);
  const name = bytes.subarray(relayEnd + 1).toString();
  const expires = bytes.readUInt32BE(65);
  return {
    endpoint_id: bytes.subarray(1, 33).toString('hex'),
    code: bytes.subarray(33, 65).toString('base64url'),
    relay: bytes.subarray(71, relayEnd).toString(),
    ...(name ? { name } : {}),
    ...(expires ? { expires_at: expires } : {}),
  };
}

test('every invitation the daemon can issue reads back as its fields', () => {
  const bytes = fc.uint8Array({ minLength: 32, maxLength: 32 });
  check(
    fc.property(
      bytes,
      bytes,
      fc.stringMatching(/^https:\/\/[a-z0-9.-]{1,60}(:[0-9]{1,5})?\/$/),
      fc.option(fc.stringMatching(/^[A-Za-z0-9-]{1,32}$/), { nil: undefined }),
      fc.oneof(fc.constant(0), fc.integer({ min: 1, max: 2 ** 32 - 1 })),
      (endpoint, code, relay, name, expires) => {
        const fields = {
          endpoint_id: Buffer.from(endpoint).toString('hex'),
          code: Buffer.from(code).toString('base64url'),
          relay,
          ...(name ? { name } : {}),
          ...(expires ? { expires_at: expires } : {}),
        };
        assert.deepEqual(readInvitation(encodeInvitation(fields)), fields);
      },
    ),
    300,
  );
});
