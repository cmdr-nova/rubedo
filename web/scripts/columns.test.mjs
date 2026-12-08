// niri's column commands on the tiled strip: widths.
import assert from 'node:assert/strict';
import test from 'node:test';
import { check, fc } from './property.mjs';
import { close, columns, leaf, tree, widths } from './tiles-fixture.mjs';

const { PRESETS, cycleWidth, setColumnWidth, shareWidth } = columns;
const { GUTTER, LEAST } = tree;

/** A strip of columns: each a window, a stack of two or three, or two tabs; `widths` in pixels. */
const strips = fc
  .record({
    kinds: fc.array(fc.constantFrom('leaf', 'stack2', 'stack3', 'tabs'), {
      minLength: 1,
      maxLength: 5,
    }),
    viewport: fc.integer({ min: 900, max: 2000 }),
    widths: fc.array(fc.integer({ min: 200, max: 900 }), {
      minLength: 5,
      maxLength: 5,
    }),
  })
  .map(({ kinds, viewport, widths: all }) => {
    let next = 0;
    const win = () => leaf(`w${next++}`);
    const children = kinds.map((kind, at) => {
      if (kind === 'leaf') return win();
      if (kind === 'tabs') return tree.tabs([win(), win()]);
      const count = kind === 'stack2' ? 2 : 3;
      return {
        ...tree.split('column', Array.from({ length: count }, win)),
        id: `stack-${at}`,
      };
    });
    const lengths = all.slice(0, kinds.length);
    const length = lengths.reduce((sum, width) => sum + width, 0);
    const root = {
      ...tree.split(
        'row',
        children,
        lengths.map((width) => width / length),
      ),
      span: (length + GUTTER * (kinds.length - 1)) / viewport,
    };
    return { root, viewport, lengths };
  });

/** Each column's windows, left to right, top to bottom. */
const layout = (root) =>
  (tree.columnRow(root) ? root.children : [root]).map(tree.windows);
const pixelWidths = (root, viewport) => [...widths(root, viewport).values()];
const first = (column) => tree.windows(column)[0];

test('n columns of 1/n fill the view exactly', () => {
  check(
    fc.property(
      fc.integer({ min: 1, max: 6 }),
      fc.integer({ min: 400, max: 3000 }),
      (n, viewport) => {
        close(n * shareWidth(1 / n, viewport) + (n - 1) * GUTTER, viewport);
      },
    ),
  );
});

test('a preset width changes only its column, and cycles back to where it began', () => {
  check(
    fc.property(
      strips,
      fc.nat(),
      fc.constantFrom(1, -1),
      ({ root, viewport, lengths }, pick, step) => {
        const at = pick % lengths.length;
        const id = first(root.children[at]);
        const next = cycleWidth(root, id, viewport, step);
        const stops = PRESETS.map((share) => shareWidth(share, viewport));
        const now = lengths[at];
        const expected =
          step > 0
            ? (stops.find((stop) => stop > now + 1) ?? stops[0])
            : (stops.findLast((stop) => stop < now - 1) ?? stops.at(-1));
        if (Math.abs(expected - now) < 0.5) return assert.equal(next, null);
        assert.ok(tree.valid(next));
        assert.deepEqual(layout(next), layout(root));
        const after = pixelWidths(next, viewport);
        lengths.forEach((width, index) =>
          close(after[index], index === at ? expected : width),
        );
        // From a preset, one step per preset comes back to it.
        let cycled = next;
        for (let i = 0; i < stops.length; i++)
          cycled = cycleWidth(cycled, id, viewport, step) ?? cycled;
        close(pixelWidths(cycled, viewport)[at], expected);
      },
    ),
  );
});

test('a column is never set narrower than its windows allow', () => {
  const root = {
    ...tree.split('row', [leaf('a'), leaf('b')]),
    span: 1,
  };
  const next = setColumnWidth(root, 'a', 10, 1000);
  close(pixelWidths(next, 1000)[0], LEAST);
});
