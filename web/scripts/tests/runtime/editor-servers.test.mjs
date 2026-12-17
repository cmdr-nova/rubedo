// What the session view says about an ACP session's editor MCP servers:
// which ones offer a sign-in, the lines on where each stands, and which
// running sign-ins belong to the list on screen. Never more of a server than
// its origin.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const strip = async (name) =>
  stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${name}`, import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  );
const formatURL = moduleURL(await strip('ui/format.ts'));
const {
  needsSignIn,
  signInOffered,
  signInLine,
  availabilityLine,
  place,
  SignIns,
} = await import(
  moduleURL(
    (await strip('runtime/editor-servers.ts')).replaceAll(
      "'../ui/format'",
      JSON.stringify(formatURL),
    ),
  )
);

const workspace = fc.constantFrom(
  '/Users/ana/code/albedo',
  '/home/dawn',
  '/srv/work/repo',
);
const availability = fc.record({
  state: fc.constantFrom('unknown', 'open', 'unavailable'),
  kind: fc.option(
    fc.constantFrom(
      'unstartable',
      'unreachable',
      'timeout',
      'refused',
      'malformed',
      'incompatible',
      'sign_in',
    ),
  ),
  reason: fc.option(fc.string({ minLength: 1 })),
});
const server = fc.oneof(
  fc.record({
    name: fc.string({ minLength: 1 }),
    kind: fc.constant('stdio'),
    origin: fc.constant(null),
    auth: fc.constant(null),
    availability,
  }),
  fc.record({
    name: fc.string({ minLength: 1 }),
    kind: fc.constant('http'),
    origin: fc.option(fc.webUrl().map((url) => new URL(url).origin)),
    auth: fc.option(
      fc.record({
        state: fc.constantFrom(
          'none',
          'needs_sign_in',
          'signed_in',
          'unavailable',
        ),
        issuer: fc.option(fc.webUrl()),
        reason: fc.option(fc.string()),
        workspace,
      }),
    ),
    availability,
  }),
);

test('only an HTTP server whose sign-in albedo runs and that asks for one needs it', () => {
  check(
    fc.property(server, (s) => {
      assert.equal(
        needsSignIn(s),
        s.kind === 'http' && s.auth?.state === 'needs_sign_in',
      );
    }),
  );
});

test('a sign-in is offered for every server albedo signs in to here, signed in or not', () => {
  check(
    fc.property(server, (s) => {
      assert.equal(
        signInOffered(s),
        s.kind === 'http' && s.auth !== null && s.auth.state !== 'unavailable',
      );
    }),
  );
});

test('the line says why a server does not sign in, or where its sign-in stands and for which workspace', () => {
  check(
    fc.property(server, (s) => {
      const line = signInLine(s);
      if (s.kind === 'stdio') return assert.match(line, /stdio/);
      if (!s.auth) return assert.match(line, /editor gives its credentials/);
      if (s.auth.state === 'unavailable')
        return assert.equal(
          line,
          `no sign-in · ${s.auth.reason ?? 'unavailable'}`,
        );
      const issuer = s.auth.issuer ? ` · at ${s.auth.issuer}` : '';
      assert.ok(line.endsWith(issuer), line);
      const rest = line.slice(0, line.length - issuer.length);
      const where = s.auth.workspace.replace(
        /^\/(Users|home)\/[^/]+(?=\/|$)/,
        '~',
      );
      if (s.auth.state === 'needs_sign_in')
        assert.equal(
          rest,
          s.auth.reason
            ? `needs sign-in for ${where} · ${s.auth.reason}`
            : `needs sign-in for ${where}`,
        );
      else if (s.auth.state === 'signed_in')
        assert.equal(rest, `signed in for ${where}`);
      else assert.equal(rest, `no sign-in asked for in ${where}`);
    }),
  );
});

test('a server the daemon calls unavailable shows its reason word for word, once', () => {
  check(
    fc.property(server, (s) => {
      const line = availabilityLine(s);
      // A server waiting for a sign-in says so once, on its sign-in line.
      const signIn = s.availability.kind === 'sign_in' && s.auth !== null;
      if (s.availability.state !== 'unavailable' || signIn)
        return assert.equal(line, null);
      assert.equal(line, s.availability.reason ?? 'unavailable');
    }),
  );
  const refused = {
    name: 'docs',
    kind: 'http',
    origin: 'https://docs.example',
    auth: null,
    availability: {
      state: 'unavailable',
      kind: 'refused',
      reason:
        "the editor's credentials were refused (HTTP 401); update them in the editor",
    },
  };
  assert.equal(
    availabilityLine(refused),
    "the editor's credentials were refused (HTTP 401); update them in the editor",
  );
});

test('a server shows its origin, or that it runs locally', () => {
  check(
    fc.property(server, (s) => {
      const shown = place(s);
      if (s.kind === 'stdio') assert.equal(shown, 'local process');
      else assert.equal(shown, s.origin ?? 'unknown origin');
    }),
  );
});

const http = (name, origin, state = 'needs_sign_in') => ({
  name,
  kind: 'http',
  origin,
  auth: { state, issuer: null, reason: null, workspace: '/srv/repo' },
  availability: { state: 'unknown', kind: null, reason: null },
});
const running = () => {
  const flow = {
    stopped: 0,
    stop() {
      this.stopped++;
    },
  };
  return flow;
};

test('a new sign-in stops the one it replaces for the same server', () => {
  const book = new SignIns(new Map());
  const docs = http('docs', 'https://docs.example');
  const first = running();
  const second = running();
  book.begin(docs, first);
  book.begin(docs, second);
  assert.equal(first.stopped, 1);
  assert.equal(second.stopped, 0);
  assert.equal(book.get(docs), second);
});

test('a refresh stops the sign-in of a server that went away or changed origin', () => {
  const book = new SignIns(new Map());
  const docs = http('docs', 'https://docs.example');
  const gone = http('gone', 'https://gone.example');
  const moved = http('moved', 'https://old.example');
  const kept = running();
  const goneFlow = running();
  const movedFlow = running();
  book.begin(docs, kept);
  book.begin(gone, goneFlow);
  book.begin(moved, movedFlow);
  const now = [docs, http('moved', 'https://new.example')];
  book.refresh(now);
  assert.equal(kept.stopped, 0);
  assert.equal(book.get(docs), kept);
  assert.equal(goneFlow.stopped, 1);
  assert.equal(book.get(gone), undefined);
  assert.equal(movedFlow.stopped, 1);
  assert.equal(book.get(moved), undefined, 'the old origin keeps nothing');
  assert.equal(
    book.get(now[1]),
    undefined,
    'the new server at the same name does not inherit the old flow',
  );
});

test('a refresh stops the sign-in of a server that no longer signs in', () => {
  const book = new SignIns(new Map());
  const docs = http('docs', 'https://docs.example');
  const flow = running();
  book.begin(docs, flow);
  book.refresh([{ ...docs, auth: null }]);
  assert.equal(flow.stopped, 1);
  assert.equal(book.get(docs), undefined);
});

test('a finished sign-in leaves the book without being stopped again', () => {
  const book = new SignIns(new Map());
  const docs = http('docs', 'https://docs.example');
  const flow = running();
  book.begin(docs, flow);
  book.finish(docs);
  assert.equal(book.get(docs), undefined);
  assert.equal(flow.stopped, 0);
});

test('another session, or none, stops every sign-in of the one before', () => {
  const book = new SignIns(new Map());
  const docs = http('docs', 'https://docs.example');
  assert.equal(book.enter('a', true), true, 'the first session is a change');
  const flow = running();
  book.begin(docs, flow);
  assert.equal(book.enter('a', true), false, 'the same session is not');
  assert.equal(flow.stopped, 0);
  assert.equal(book.enter('b', true), true);
  assert.equal(flow.stopped, 1);
  assert.equal(book.get(docs), undefined);

  const next = running();
  book.begin(docs, next);
  assert.equal(book.enter('b', false), true, 'a session that is not ACP');
  assert.equal(next.stopped, 1);
  assert.equal(book.get(docs), undefined);
});

test('the book clears the map it was given, which a view reads reactively', () => {
  const map = new Map();
  const book = new SignIns(map);
  book.begin(http('docs', 'https://docs.example'), running());
  book.stopAll();
  assert.equal(map.size, 0);
});
