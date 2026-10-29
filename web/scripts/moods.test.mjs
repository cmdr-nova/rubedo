// A daemon run cannot inspect client animation selection or browser cache identity.
// Exercise the real picker/cache: mode changes must invalidate a stretch without
// rerolling on every render or changing connection, compaction and stopping cues.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import vm from 'node:vm';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/moods.ts', import.meta.url), 'utf8'));
const moods = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
const live = (await readFile(new URL('../src/lib/live.svelte.ts', import.meta.url), 'utf8')).replace(/^import .*;\n/gm, '').replaceAll('export ', '');

function fixture() {
  let rolls = 0;
  const context = vm.createContext({ ...moods, $state: (value) => value, Math: Object.assign(Object.create(Math), { random: () => { rolls++; return 0.25; } }) });
  vm.runInContext(stripTypeScriptTypes(`${live}\nthis.readFrames = liveFrames;`), context);
  return { frames: context.readFrames, rolls: () => rolls };
}


// The two clients mirror animation assets; drift in order changes the seeded face.
test('web fast frames keep the terminal pool order and seeded choice', async () => {
  const go = await readFile(new URL('../../cli/internal/tui/moods.go', import.meta.url), 'utf8');
  const block = go.match(/var fastAnimations = \[\]\[\]string\{([\s\S]*?)\n\}/)?.[1];
  assert.ok(block, 'terminal fast pool must be declared');
  const pool = [...block.matchAll(/\{([^{}]+)\}/g)].map((row) => [...row[1].matchAll(/"(?:[^"\\]|\\.)*"/g)].map((value) => JSON.parse(value[0])));
  assert.ok(pool.length > 0);
  const mask = (1n << 64n) - 1n;
  for (const mood of ['preparing', 'thinking', 'responding', 'working']) {
    for (let seed = 0; seed < 64; seed++) {
      let hash = BigInt(seed);
      for (const byte of new TextEncoder().encode(mood)) hash = ((hash ^ BigInt(byte)) * 1099511628211n) & mask;
      assert.deepEqual(moods.frames(mood, seed, true), pool[Number(hash % BigInt(pool.length))]);
    }
  }
});

test('one animation holds per session and mood until fast mode changes', () => {
  const f = fixture();
  const normal = f.frames('one', 'thinking', false);
  assert.equal(f.frames('one', 'thinking', false), normal);
  assert.equal(f.rolls(), 1);
  const fast = f.frames('one', 'thinking', true);
  assert.notDeepEqual(fast, normal);
  assert.equal(f.frames('one', 'thinking', true), fast);
  assert.equal(f.rolls(), 2);
  f.frames('two', 'thinking', false);
  assert.equal(f.frames('one', 'thinking', true), fast, 'another session must not replace this stretch');
  const work = f.frames('one', 'working', true);
  assert.equal(f.frames('one', 'working', true), work);
  assert.equal(f.rolls(), 4);
  assert.deepEqual(f.frames('one', 'working', false), moods.frames('working', 2 ** 46, false));
  assert.equal(f.rolls(), 5);
});

test('fast mode changes active faces but preserves special waiting and stopping cues', () => {
  for (const mood of ['preparing', 'thinking', 'responding', 'working']) {
    for (let seed = 0; seed < 32; seed++) {
      assert.notDeepEqual(moods.frames(mood, seed, true), moods.frames(mood, seed, false));
      assert.deepEqual(moods.frames(mood, seed), moods.frames(mood, seed, false));
    }
  }
  for (const mood of ['connecting', 'compacting', 'stopping']) {
    for (let seed = 0; seed < 32; seed++) assert.deepEqual(moods.frames(mood, seed, true), moods.frames(mood, seed, false));
  }
});
