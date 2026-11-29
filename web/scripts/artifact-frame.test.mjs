// An artifact's page is untrusted. In a paired browser the app answers its
// requests, so `frameRequest` decides what the page can reach on the daemon:
// its own files, and its own saved state and errors. A request it lets
// through outside the artifact's folder would hand the page the daemon.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from './property.mjs';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../src/lib/artifact-frame.ts', import.meta.url),
    'utf8',
  ),
).replace("import { apiFetch } from './transport';", '');
const { frameRequest, frameRoot } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const root = frameRoot({ id: 'art1', key: 'k3y' });

test('a page reads its files and saves only its own state and errors', () => {
  for (const [method, path, allowed] of [
    ['GET', root + '2/index.html', true],
    ['HEAD', root + '2/img/a%20dot.png', true],
    ['GET', root + '2/.albedo/version?after=2', true],
    ['POST', root + '2/.albedo/state', true],
    ['POST', root + '2/.albedo/errors', true],
    ['POST', root + '2/.albedo/message', false],
    ['POST', root + '2/index.html', false],
    ['PUT', root + '2/.albedo/state', false],
    ['DELETE', root + '2/index.html', false],
    ['GET', '/frame/art1.other/2/index.html', false],
    ['GET', '/sessions', false],
    ['GET', root + '../../sessions', false],
    ['GET', root + '2/%2e%2e/%2E%2E/sessions', false],
    ['GET', root + '2/..%2fsessions', false],
    ['GET', root + '2\\..\\sessions', false],
    ['GET', root + '2//index.html', false],
    ['GET', undefined, false],
  ]) {
    const target = frameRequest(root, method, path);
    assert.equal(target !== null, allowed, `${method} ${path}`);
    if (target) assert.equal(target, '/api/extensions/artifacts' + path);
  }
  assert.equal(
    frameRequest(root, 'GET', root + '2/docs/'),
    '/api/extensions/artifacts' + root + '2/docs/index.html',
  );
  assert.equal(
    frameRequest(root, 'GET', root + '2/report (1), final;[v2].png?a=(b)'),
    '/api/extensions/artifacts' +
      root +
      '2/report %281%29%2C final%3B%5Bv2%5D.png?a=(b)',
  );
});

test('no accepted request leaves the artifact folder', async () => {
  const piece = fc.oneof(
    fc.constantFrom(
      '..',
      '.',
      '',
      '%2e%2e',
      '%2E.',
      '.albedo',
      'state',
      'a',
      '%2f',
      '\\',
    ),
    fc.string({ maxLength: 6 }),
  );
  await check(
    fc.property(
      fc.constantFrom('GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'PATCH'),
      fc.constantFrom(root, '/frame/', '/', ''),
      fc.array(piece, { maxLength: 6 }),
      (method, prefix, pieces) => {
        const target = frameRequest(root, method, prefix + pieces.join('/'));
        if (target === null) return;
        // Resolve the address as a server would and see where it lands.
        const resolved = new URL(target, 'http://daemon.invalid').pathname;
        const plain = resolved
          .replace(/%2e/gi, '.')
          .replace(/%2f/gi, '/')
          .replace(/%5c/gi, '\\');
        assert.equal(plain, resolved, target);
        assert.ok(
          resolved.startsWith('/api/extensions/artifacts' + root),
          target,
        );
        if (method === 'POST')
          assert.match(resolved, /\/\.albedo\/(state|errors)$/);
        else assert.ok(method === 'GET' || method === 'HEAD', target);
      },
    ),
    2000,
  );
});

// A paired browser cannot put `#`, `?`, or `%` in a path to its daemon
// (native/iroh/src/routes.rs), so such a file is read by name. The fixture
// fixes what the browser sends; the helper's and the daemon's tests read it
// too (native/iroh/src/frame_selectors.rs, e2e/artifacts_test.py).
const selectors = JSON.parse(
  await readFile(
    new URL(
      '../../test/fixtures/artifact-file-selectors.json',
      import.meta.url,
    ),
    'utf8',
  ),
);

test('a page names each of its files as the fixture says', () => {
  for (const { reference, target } of selectors.reads) {
    // As the artifact document resolves a page's reference.
    const url = new URL(reference, `https://artifact.invalid${root}1/`);
    assert.equal(
      frameRequest(root, 'GET', url.pathname + url.search),
      target,
      reference,
    );
  }
});

test('a file selector names exactly the file the page named', async () => {
  const segment = fc.string({
    unit: fc.constantFrom(...'ab#?% ./\\é(,)&=+'),
    minLength: 1,
    maxLength: 6,
  });
  await check(
    fc.property(
      fc.array(segment, { minLength: 1, maxLength: 3 }),
      fc.constantFrom('', '?name=other', '?a=1&name=x'),
      (segments, query) => {
        const path =
          root + '1/' + segments.map(encodeURIComponent).join('/') + query;
        const target = frameRequest(root, 'GET', path);
        const plain = segments.every((one) => !/[#?%]/.test(one));
        const escapes = segments.some((one) => one === '.' || one === '..');
        if (escapes || segments.some((one) => /[/\\]/.test(one))) {
          assert.equal(target, null, path);
          return;
        }
        const url = new URL(target, 'http://daemon.invalid');
        const prefix = `/api/extensions/artifacts${root}1/`;
        if (plain) {
          // An ordinary path, with the page's own query kept.
          assert.deepEqual(
            url.pathname
              .slice(prefix.length)
              .split('/')
              .map(decodeURIComponent),
            segments,
          );
          assert.equal(url.search, query);
          return;
        }
        assert.equal(url.pathname, `${prefix}.albedo/file`);
        assert.deepEqual(url.searchParams.getAll('name'), [segments.join('/')]);
        assert.deepEqual([...url.searchParams.keys()], ['name']);
      },
    ),
    2000,
  );
});
