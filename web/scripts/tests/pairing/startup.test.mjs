// The reload for a computer that speaks another protocol version
// (lib/startup.ts). Each reload starts the module again over the same session
// storage, as a real reload does.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;

test('a refused protocol reloads once until a connection is admitted', async () => {
  const invitationURL = moduleURL(
    'export const carriedInvitation = () => null;',
  );
  const source = stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/pairing/startup.ts', import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  ).replace("'./invitation'", `'${invitationURL}'`);
  let pages = 0;
  // A fresh module instance, as a reloaded page has.
  const page = () => import(moduleURL(`${source}\n// page ${++pages}`));
  globalThis.addEventListener = () => {};

  await check(
    fc.asyncProperty(
      fc.array(fc.constantFrom('refused', 'admitted', 'stage reload')),
      async (events) => {
        const stored = new Map();
        globalThis.sessionStorage = {
          getItem: (key) => stored.get(key) ?? null,
          setItem: (key, value) => stored.set(key, String(value)),
          removeItem: (key) => stored.delete(key),
        };
        let reloads = 0;
        let onReload = null;
        globalThis.location = {
          hash: '',
          reload: () => {
            reloads++;
            onReload?.();
          },
        };
        let startup = await page();
        let guarded = false;
        for (const event of events) {
          if (event === 'admitted') {
            startup.protocolMatched();
            guarded = false;
          } else if (event === 'stage reload') {
            // Gate code missing for a stale build reloads on its own guard,
            // whatever the protocol guard holds, and the reloaded gate loads.
            const before = reloads;
            let missed;
            const reloaded = new Promise((resolve) => {
              missed = setImmediate(resolve);
              onReload = () => {
                clearImmediate(missed);
                onReload = null;
                resolve();
              };
            });
            const loading = startup.load('gate', async () => {
              throw new Error('missing');
            });
            try {
              await Promise.race([loading, reloaded]);
            } finally {
              clearImmediate(missed);
              onReload = null;
            }
            assert.equal(reloads, before + 1);
            startup = await page();
            await startup.load('gate', async () => {});
          } else {
            const before = reloads;
            const reloaded = startup.reloadForProtocol();
            assert.equal(reloaded, !guarded);
            assert.equal(reloads, before + (reloaded ? 1 : 0));
            if (reloaded) startup = await page();
            guarded = true;
          }
        }
      },
    ),
    100,
  );
});
