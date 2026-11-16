// Shell history receipts are human messages; storage-only output must not inflate the context graph.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = await readFile(
  new URL('../src/lib/context.ts', import.meta.url),
  'utf8',
);
const code = stripTypeScriptTypes(source, { mode: 'transform' }).replace(
  /import type .*?;\n/g,
  '',
);
const moduleURL = `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const { computeSegments } = await import(moduleURL);
let historyId = 0;
// The daemon's `shell_commands.model_text` size: fixed receipt text plus the
// output cut at 16 KiB on a UTF-8 boundary.
const modelTextBytes = (command, output) => {
  const encoder = new TextEncoder();
  const preview = encoder.encodeInto(output, new Uint8Array(16_384)).written;
  const head = `[Human shell command; not a model tool call]\n$ ${command}\nStatus: completed (exit 0)\n\nRead full retained output with await output.read_shell("shell-1", offset=0, limit=4000). Continue with next_offset (UTF-8 bytes). Resource: /sessions/${'0'.repeat(36)}/shell-commands/shell-1/output`;
  return encoder.encode(head).byteLength + preview;
};
const receipt = (
  output,
  id = `history-${++historyId}`,
  command = 'cat file',
) => ({
  kind: 'shell_command',
  id,
  content: [
    {
      kind: 'json',
      field: 'shell_command',
      value: {
        id: 'shell-1',
        command,
        status: 'completed',
        exit_code: 0,
        output,
        output_bytes: output.length * 4,
        model_text_bytes: modelTextBytes(command, output),
        truncated: false,
        error: null,
      },
    },
  ],
});
const tool = (text = 'tool result') => ({
  kind: 'tool_result',
  id: `tool-${++historyId}`,
  content: [{ kind: 'text', text }],
});
const segments = (entries, total = 1_000_000_000) =>
  computeSegments(total, null, entries);
const cats = (items) => items.map(({ key, tokens }) => [key, tokens]);
const tokens = (items, key) =>
  items.find((part) => part.key === key)?.tokens ?? 0;

test('shell command previews count as messages alongside real tool output', () => {
  const result = segments([
    receipt('short'),
    tool('tool output '.repeat(1000)),
  ]);
  assert.ok(tokens(result, 'msg') > 0);
  assert.ok(tokens(result, 'tool') > 0);
});

test('shell output beyond the 16 KiB model preview does not change its graph weight', () => {
  const mixedTool = tool('tool result '.repeat(1000));
  assert.deepEqual(
    cats(segments([receipt('x'.repeat(64 * 1024)), mixedTool])),
    cats(segments([receipt('x'.repeat(16_384)), mixedTool])),
  );
});

test('longer output below the preview cap weighs more in a message/tool mixture', () => {
  const mixedTool = tool('tool result '.repeat(1000));
  const short = segments([receipt('x'.repeat(100)), mixedTool]);
  const longer = segments([receipt('x'.repeat(2000)), mixedTool]);
  assert.ok(tokens(longer, 'msg') > tokens(short, 'msg'));
});

test('multibyte output is bounded by UTF-8 bytes in hydrated receipts', () => {
  const mixedTool = tool('tool result '.repeat(1000));
  assert.deepEqual(
    cats(segments([receipt('é'.repeat(10_000)), mixedTool])),
    cats(segments([receipt('é'.repeat(8_192)), mixedTool])),
  );
});

test('UTF-8 preview cap excludes a codepoint that crosses the byte boundary', () => {
  const mixedTool = tool('tool result '.repeat(1000));
  for (let pad = 0; pad < 4; pad++) {
    const command = `cat file${' '.repeat(pad)}`;
    assert.deepEqual(
      cats(
        segments([
          receipt(`${'x'.repeat(16_383)}😀`, undefined, command),
          mixedTool,
        ]),
      ),
      cats(
        segments([receipt('x'.repeat(16_383), undefined, command), mixedTool]),
      ),
    );
  }
});

test('referenced shell receipts are remeasured after same-id hydration', () => {
  const referenced = {
    kind: 'shell_command',
    id: 'same-entry',
    content: [
      {
        kind: 'reference',
        reference: { field: 'shell_command', bytes: 65_000, url: '/history/1' },
      },
    ],
  };
  const hydrated = receipt('visible output', 'same-entry');
  const before = segments([referenced, tool('tool result '.repeat(1000))]);
  const after = segments([hydrated, tool('tool result '.repeat(1000))]);
  assert.ok(!before.some((part) => part.key === 'msg'));
  assert.ok(tokens(after, 'msg') > 0);
  assert.ok(tokens(after, 'tool') > 0);
});
