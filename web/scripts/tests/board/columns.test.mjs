// niri's column commands on the tiled strip: widths, consuming and expelling, centering.
import assert from 'node:assert/strict';
import test from 'node:test';
import { check, fc } from '../../property.mjs';
import { close, columns, leaf, tree, widths } from './tiles-fixture.mjs';

const {
  PRESETS,
  consume,
  centerColumn,
  centerVisible,
  consumeOrExpel,
  cycleWidth,
  expel,
  setColumnWidth,
  shareWidth,
} = columns;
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

// Found reviewing the board: an expelled side-by-side pair folds into the
// strip as two columns, and its extra gutter shrank every other column.
test('expelling a side-by-side pair keeps the other columns at their widths', () => {
  const viewport = 1164;
  const pair = tree.split('row', [leaf('b'), leaf('c')]);
  const stack = { ...tree.split('column', [leaf('a'), pair]), id: 'stack' };
  const root = {
    ...tree.split('row', [stack, leaf('d')], [0.6, 0.4]),
    span: 1,
  };
  const before = pixelWidths(root, viewport);
  const next = expel(root, 'a', viewport);
  assert.deepEqual(layout(next), [['a'], ['b'], ['c'], ['d']]);
  const after = pixelWidths(next, viewport);
  close(after[0], before[0]);
  close(after[3], before[1]);
  close(after[1] + after[2], before[0]);
});

// Found reviewing the board: a window in a side-by-side pair inside a stack
// took its partner along when it left its column.
test('consume-or-expel takes only the selected window out of a pair in a stack', () => {
  const viewport = 1164;
  const pair = tree.split('row', [leaf('b'), leaf('c')]);
  const stack = { ...tree.split('column', [leaf('a'), pair]), id: 'stack' };
  const root = {
    ...tree.split('row', [stack, leaf('d')], [0.5, 0.5]),
    span: 1,
  };
  const before = pixelWidths(root, viewport);
  const next = consumeOrExpel(root, 'b', 'left', viewport);
  assert.deepEqual(layout(next), [['b'], ['a', 'c'], ['d']]);
  const after = pixelWidths(next, viewport);
  close(after[0], before[0]);
  close(after[1], before[0]);
  close(after[2], before[1]);
});

test('consuming takes the top window from the right to the bottom, keeping every other width', () => {
  check(
    fc.property(strips, fc.nat(), ({ root, viewport, lengths }, pick) => {
      const at = pick % lengths.length;
      const id = first(root.children[at]);
      const next = consume(root, id, viewport);
      const before = layout(root);
      if (at + 1 >= before.length) return assert.equal(next, null);
      assert.ok(tree.valid(next));
      const expected = before.map((column) => [...column]);
      const taken = expected[at + 1].shift();
      expected[at].push(taken);
      const emptied = expected[at + 1].length === 0;
      if (emptied) expected.splice(at + 1, 1);
      assert.deepEqual(layout(next), expected);
      const kept = [...lengths];
      if (emptied) kept.splice(at + 1, 1);
      pixelWidths(next, viewport).forEach((width, index) =>
        close(width, kept[index]),
      );
    }),
  );
});

test('expelling the bottom window and consuming it again restores the strip', () => {
  check(
    fc.property(strips, fc.nat(), ({ root, viewport, lengths }, pick) => {
      const at = pick % lengths.length;
      const id = first(root.children[at]);
      const out = expel(root, id, viewport);
      const before = layout(root);
      if (before[at].length < 2) return assert.equal(out, null);
      assert.ok(tree.valid(out));
      const expected = before.map((column) => [...column]);
      expected.splice(at + 1, 0, [expected[at].pop()]);
      assert.deepEqual(layout(out), expected);
      const outWidths = pixelWidths(out, viewport);
      close(outWidths[at + 1], lengths[at]);
      const back = consume(out, id, viewport);
      assert.deepEqual(layout(back), before);
      pixelWidths(back, viewport).forEach((width, index) =>
        close(width, lengths[index]),
      );
    }),
  );
});

/** Strips whose columns hold sections, side-by-side pairs and canvases too: a window, a section of one or two, a stack holding a pair, or a canvas. */
const mixedStrips = fc
  .record({
    kinds: fc.array(
      fc.constantFrom('leaf', 'section1', 'section2', 'pairStack', 'canvas'),
      { minLength: 1, maxLength: 5 },
    ),
    viewport: fc.integer({ min: 900, max: 2000 }),
    widths: fc.array(fc.integer({ min: 300, max: 900 }), {
      minLength: 5,
      maxLength: 5,
    }),
  })
  .map(({ kinds, viewport, widths: all }) => {
    let next = 0;
    const win = () => leaf(`w${next++}`);
    const children = kinds.map((kind, at) => {
      if (kind === 'leaf') return win();
      if (kind === 'canvas')
        return tree.canvas([{ tile: win(), x: 0, y: 0, width: 300, z: 0 }]);
      if (kind === 'pairStack')
        return {
          ...tree.split('column', [win(), tree.split('row', [win(), win()])]),
          id: `stack-${at}`,
        };
      const inside = kind === 'section1' ? [win()] : [win(), win()];
      return { ...tree.split('row', inside), name: `section ${at}` };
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
    return { root, viewport };
  });

// Found reviewing: the lone window of a section left an empty column behind
// whose width every other column took.
test('consume-or-expel keeps every column it does not touch at its width, and leaves a canvas alone', () => {
  check(
    fc.property(
      mixedStrips,
      fc.nat(),
      fc.constantFrom('left', 'right'),
      ({ root, viewport }, pick, side) => {
        const all = tree.windows(root);
        const id = all[pick % all.length];
        const next = consumeOrExpel(root, id, side, viewport);
        if (tree.canvasOf(root, id)) return assert.equal(next, null);
        if (!next) return;
        assert.ok(tree.valid(next));
        assert.deepEqual(tree.windows(next).sort(), [...all].sort());
        const key = (column) => tree.windows(column).sort().join(' ');
        const width = (tile, viewport) =>
          new Map(
            tile.children.map((column, at) => [
              key(column),
              pixelWidths(tile, viewport)[at],
            ]),
          );
        const before = width(root, viewport);
        for (const [column, after] of width(next, viewport))
          if (before.has(column) && !column.split(' ').includes(id))
            close(after, before.get(column));
      },
    ),
  );
});

test('consume-or-expel moves a stacked window out beside it, and a lone one into the next column', () => {
  check(
    fc.property(
      strips,
      fc.nat(),
      fc.nat(),
      fc.constantFrom('left', 'right'),
      ({ root, viewport, lengths }, pick, row, side) => {
        const at = pick % lengths.length;
        const before = layout(root);
        const id = before[at][row % before[at].length];
        const next = consumeOrExpel(root, id, side, viewport);
        const expected = before.map((column) => [...column]);
        const kept = [...lengths];
        if (before[at].length > 1) {
          expected[at] = expected[at].filter((window) => window !== id);
          const index = side === 'left' ? at : at + 1;
          expected.splice(index, 0, [id]);
          kept.splice(index, 0, lengths[at]);
        } else {
          const to = side === 'left' ? at - 1 : at + 1;
          if (to < 0 || to >= before.length) return assert.equal(next, null);
          expected[to].push(id);
          expected.splice(at, 1);
          kept.splice(at, 1);
        }
        assert.ok(tree.valid(next));
        assert.deepEqual(layout(next), expected);
        pixelWidths(next, viewport).forEach((width, index) =>
          close(width, kept[index]),
        );
      },
    ),
  );
});

/** Each column's left edge and width in the strip, as the browser lays them out. */
const edges = (root, viewport) => {
  let left = 0;
  return pixelWidths(root, viewport).map((width) => {
    const column = { left, width };
    left += width + GUTTER;
    return column;
  });
};

test('centering puts the column in the middle of the view, or a wide one at its left edge, as far as the strip scrolls', () => {
  check(
    fc.property(strips, fc.nat(), ({ root, viewport, lengths }, pick) => {
      const at = pick % lengths.length;
      const offset = centerColumn(root, first(root.children[at]), viewport);
      const end = root.span * viewport - viewport;
      if (end <= 0.5) return assert.equal(offset, null);
      assert.ok(offset >= -1e-6 && offset <= end + 1e-6);
      const { left, width } = edges(root, viewport)[at];
      // Where it would sit with the strip free to scroll anywhere.
      const ideal = width >= viewport ? left : left + width / 2 - viewport / 2;
      if (ideal >= 0 && ideal <= end) close(offset, ideal);
      else close(offset, ideal < 0 ? 0 : end);
    }),
  );
});

test('centering the visible columns centres exactly those wholly in view', () => {
  check(
    fc.property(
      strips,
      fc.integer({ min: -400, max: 3000 }),
      ({ root, viewport }, offset) => {
        const shown = edges(root, viewport).filter(
          ({ left, width }) =>
            left >= offset - 0.5 && left + width <= offset + viewport + 0.5,
        );
        const next = centerVisible(root, offset, viewport);
        const end = root.span * viewport - viewport;
        if (!shown.length || end <= 0.5) return assert.equal(next, null);
        assert.ok(next >= -1e-6 && next <= end + 1e-6);
        const left = shown[0].left;
        const right = shown.at(-1).left + shown.at(-1).width;
        const ideal = (left + right) / 2 - viewport / 2;
        if (ideal >= 0 && ideal <= end)
          close(left - next, viewport - (right - next));
        else close(next, ideal < 0 ? 0 : end);
      },
    ),
  );
});

test('a board whose columns fit, without a scrolling strip, has nothing to centre', () => {
  const root = tree.split('row', [leaf('a'), leaf('b')]);
  assert.equal(centerColumn(root, 'a', 1000), null);
  assert.equal(centerVisible(root, 0, 1000), null);
});
