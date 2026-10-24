// Python cell title extraction and edge cases across burst and transcript surfaces.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/burst.ts', import.meta.url), 'utf8'));
const { pythonCellTitle } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);

test('python cell title extracts leading comment and strips hash', () => {
  assert.equal(pythonCellTitle('# find which go files label python cells\nprint(1)'), 'find which go files label python cells');
  assert.equal(pythonCellTitle('### heading title\nprint(1)'), 'heading title');
  assert.equal(pythonCellTitle('   # indented comment\nprint(1)'), 'indented comment');
  assert.equal(pythonCellTitle('#compact_comment\nprint(1)'), 'compact_comment');
});

test('python cell title handles shebang as code line', () => {
  assert.equal(pythonCellTitle('#!/usr/bin/env python3\nprint(1)'), 'print(1)');
  assert.equal(pythonCellTitle('#!/usr/bin/env python3'), '#!/usr/bin/env python3');
});

test('python cell title falls back from empty comments to code lines', () => {
  assert.equal(pythonCellTitle('#\nprint(1)'), 'print(1)');
  assert.equal(pythonCellTitle('#   \nprint(1)'), 'print(1)');
  assert.equal(pythonCellTitle('#\n#'), '#');
});

test('python cell title treats docstrings on line 1 as code', () => {
  assert.equal(pythonCellTitle('"""# markdown heading\nbody"""'), '"""# markdown heading');
});

test('python cell title handles plain code without comment', () => {
  assert.equal(pythonCellTitle('\n\nimport os\nprint(1)'), 'import os');
  assert.equal(pythonCellTitle('print(1)\nprint(2)'), 'print(1)');
});

test('python cell title handles windows line endings and unicode', () => {
  assert.equal(pythonCellTitle('\r\n# windows title\r\nx = 1\r\n'), 'windows title');
  assert.equal(pythonCellTitle('# 東京e\u0301界\nprint(1)'), '東京e\u0301界');
});

test('python cell title handles empty and whitespace inputs', () => {
  assert.equal(pythonCellTitle(''), '');
  assert.equal(pythonCellTitle('   \n  \t  \n'), '');
});
