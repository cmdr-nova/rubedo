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
