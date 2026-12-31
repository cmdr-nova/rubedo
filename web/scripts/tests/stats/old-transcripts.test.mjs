// The question about old transcripts is asked once, the daemon is told only
// what a person chose, and closing the progress does not hide the end.
// Compile the real store and stub only its HTTP calls.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test, { mock } from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const apiURL = moduleURL(`
  export const daemon = { status: 'none', chosen: [], refuse: false };
  const now = () => ({ status: daemon.status, old_bytes: 4.3e9, percent: 42, saved_bytes: 2e9, failure: null });
  export const historyCompressionSupported = async () => true;
  export const getHistoryCompression = async () => now();
  export async function chooseHistoryCompression(choice) {
    if (daemon.refuse) throw new Error('refused');
    daemon.chosen.push(choice);
    daemon.status = choice === 'compress' ? 'running' : 'kept';
    return now();
  }
`);
const { daemon } = await import(apiURL);
const code = compileModule(
  stripTypeScriptTypes(
    await readFile(
      new URL(
        '../../../src/lib/usage/old-transcripts.svelte.ts',
        import.meta.url,
      ),
      'utf8',
    ),
    { mode: 'transform' },
  ),
  { filename: 'old-transcripts.svelte.js', generate: 'client' },
).js.code.replace(
  /from (['"])(.*?)\1/g,
  (_, _quote, path) =>
    `from ${JSON.stringify(path === '../api' ? apiURL : import.meta.resolve(path))}`,
);
const { choose, offerCompression, oldTranscripts } = await import(
  moduleURL(code)
);

async function pass(ms) {
  for (let turn = 0; turn < 20; turn++) await Promise.resolve();
  mock.timers.tick(ms);
  for (let turn = 0; turn < 20; turn++) await Promise.resolve();
}

test('asks once measured, runs after yes and tells of the end', async () => {
  mock.timers.enable({ apis: ['setTimeout'] });
  try {
    const offered = offerCompression();
    await pass(0);
    assert.equal(oldTranscripts.shown, null);
    daemon.status = 'undecided';
    await pass(10_000);
    await offered;
    assert.equal(oldTranscripts.shown, 'ask');
    assert.deepEqual(daemon.chosen, []);

    daemon.refuse = true;
    await choose('compress');
    assert.equal(oldTranscripts.shown, 'refused');
    daemon.refuse = false;
    const run = choose('compress');
    await pass(2_000);
    assert.equal(oldTranscripts.shown, 'running');
    assert.deepEqual(daemon.chosen, ['compress']);

    oldTranscripts.shown = null;
    await pass(2_000);
    assert.equal(oldTranscripts.shown, null);
    daemon.status = 'finished';
    await pass(2_000);
    await run;
    assert.equal(oldTranscripts.shown, 'finished');
  } finally {
    mock.timers.reset();
  }
});

test('no leaves them alone and says nothing more', async () => {
  daemon.chosen = [];
  daemon.status = 'undecided';
  await offerCompression();
  oldTranscripts.shown = null;
  await choose('keep');
  assert.deepEqual(daemon.chosen, ['keep']);
  assert.equal(oldTranscripts.shown, null);
  await offerCompression();
  assert.equal(oldTranscripts.shown, null);
});
