// VirtualList row placement: padding and gap margins must land every drawn row
// at its virtualizer coordinate even mid-flush when Svelte has added or dropped
// rows ahead of an update, and consecutive rows must stay exactly one gap apart.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;

const source = await readFile(
  new URL('../../../src/lib/chat/virtual.svelte.ts', import.meta.url),
  'utf8',
);
let compiled = compileModule(
  stripTypeScriptTypes(source, { mode: 'transform' }),
  {
    filename: 'virtual.svelte.js',
    generate: 'client',
  },
).js.code;
compiled = compiled.replace(
  /from (['"])(.*?)\1/g,
  (_, _quote, path) => `from ${JSON.stringify(import.meta.resolve(path))}`,
);
const { placeVirtualRows } = await import(moduleURL(compiled));

function buildMeasured(heights, gap, scrollMargin) {
  let cursor = scrollMargin;
  const measured = heights.map((height, index) => {
    const start = cursor;
    const end = start + height;
    cursor = end + gap;
    return { index, start, end };
  });
  const totalSize = heights.length
    ? measured[measured.length - 1].end - scrollMargin
    : 0;
  return { measured, totalSize };
}

function px(value) {
  assert.ok(value.endsWith('px'), `expected px value, got ${value}`);
  return Number(value.slice(0, -2));
}

test('placed rows land at their shifted coordinates with zero tear between adjacent rows', () => {
  check(
    fc.property(
      fc.array(fc.integer({ min: 16, max: 400 }), {
        minLength: 1,
        maxLength: 30,
      }),
      fc.integer({ min: 0, max: 32 }),
      fc.integer({ min: 0, max: 200 }),
      fc.integer({ min: -500, max: 500 }),
      fc.integer({ min: 0, max: 29 }),
      fc.uniqueArray(fc.integer({ min: 0, max: 29 }), {
        minLength: 1,
        maxLength: 30,
      }),
      (heights, gap, scrollMargin, held, firstItemSeed, rawIndices) => {
        const { measured, totalSize } = buildMeasured(
          heights,
          gap,
          scrollMargin,
        );
        const firstItemIndex = firstItemSeed % heights.length;
        const items = [
          {
            index: firstItemIndex,
            start: measured[firstItemIndex].start - held,
            end: measured[firstItemIndex].end - held,
          },
        ];
        const drawnIndices = [
          ...new Set(rawIndices.map((i) => i % heights.length)),
        ].sort((a, b) => a - b);
        const children = drawnIndices.map((index) => ({
          dataset: { index: String(index) },
          style: { marginTop: '' },
        }));
        const list = {
          children,
          style: { paddingTop: '', paddingBottom: '' },
        };

        placeVirtualRows(list, {
          gap,
          scrollMargin,
          totalSize,
          items,
          measured,
        });

        const paddingTop = px(list.style.paddingTop);
        const paddingBottom = px(list.style.paddingBottom);
        let top = scrollMargin + paddingTop;
        for (let i = 0; i < drawnIndices.length; i++) {
          const idx = drawnIndices[i];
          const marginTop = px(children[i].style.marginTop);
          if (i === 0) {
            assert.equal(marginTop, 0);
          } else {
            const prevIdx = drawnIndices[i - 1];
            if (idx === prevIdx + 1) {
              // Consecutive rows must sit exactly one flex gap apart (zero tear).
              assert.equal(marginTop, 0);
            } else {
              assert.equal(
                marginTop,
                measured[idx].start - measured[prevIdx].end - gap,
              );
            }
            top += gap + marginTop;
          }
          assert.equal(top, measured[idx].start - held);
          top += heights[idx];
        }
        const drawnSpan = top - (scrollMargin + paddingTop);
        assert.equal(paddingTop + drawnSpan + paddingBottom, totalSize);
      },
    ),
  );
});

test('empty or stale DOM children leave zero padding and never corrupt valid rows', () => {
  const { measured, totalSize } = buildMeasured([40, 60, 80], 8, 12);
  const empty = { children: [], style: { paddingTop: '', paddingBottom: '' } };
  placeVirtualRows(empty, {
    gap: 8,
    scrollMargin: 12,
    totalSize,
    items: [],
    measured,
  });
  assert.equal(empty.style.paddingTop, '0px');
  assert.equal(empty.style.paddingBottom, '0px');

  // A stale DOM row with an index past the current measured cache is ignored.
  const stale = { dataset: { index: '99' }, style: { marginTop: '' } };
  const kept = { dataset: { index: '1' }, style: { marginTop: '' } };
  const list = {
    children: [stale, kept],
    style: { paddingTop: '', paddingBottom: '' },
  };
  placeVirtualRows(list, {
    gap: 8,
    scrollMargin: 12,
    totalSize,
    items: [measured[1]],
    measured,
  });
  assert.equal(stale.style.marginTop, '');
  assert.equal(kept.style.marginTop, '0px');
  assert.equal(list.style.paddingTop, `${measured[1].start - 12}px`);
  assert.equal(
    list.style.paddingBottom,
    `${totalSize - (measured[1].end - 12)}px`,
  );
});
