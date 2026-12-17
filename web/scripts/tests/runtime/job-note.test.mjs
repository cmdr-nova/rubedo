// The terminal client summarizes the same notes
// (cli/internal/tui/chat/jobnote/note_test.go), so both read their cases from one file.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/runtime/job-note.ts', import.meta.url),
    'utf8',
  ),
);
const { summarizeJobNote } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);
const { cases } = JSON.parse(
  await readFile(
    new URL(
      '../../../../apps/albedo/test/fixtures/job-notes/cases.json',
      import.meta.url,
    ),
    'utf8',
  ),
);

for (const { name, text, want } of cases)
  test(name, () => assert.equal(summarizeJobNote(text), want));
