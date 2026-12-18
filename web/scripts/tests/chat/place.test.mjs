// The chat keeps the reader's place in the DOM; the arithmetic that decides
// how far to scroll is pure, so its two rules are checked here directly.
import assert from 'node:assert/strict';
import test from 'node:test';
import { holdBy, placeOf } from '../../../src/lib/chat/place.ts';

test('a row that grows at the top of the view keeps the edge as many pixels in', () => {
  // A collapsed trace of 30px whose top is 10px above the edge, opened to 3000px.
  const place = placeOf({ top: 90, height: 30 }, 100, 1, 800);
  assert.equal(holdBy(place, { top: 90, height: 3000 }, 100, 1, 800), 0);
  // A row above it that grew by 50px moved it down: the scroll follows.
  assert.equal(holdBy(place, { top: 140, height: 3000 }, 100, 1, 800), 50);
});

test('a thread of another width keeps the edge as far through the row', () => {
  const place = placeOf({ top: 0, height: 200 }, 100, 1, 800);
  // Narrower, the row rewrapped to 400px: half way through is 200px in.
  assert.equal(holdBy(place, { top: 0, height: 400 }, 100, 1, 600), 100);
});

test('zoomed, screen pixels count as thread pixels', () => {
  const place = placeOf({ top: 80, height: 100 }, 100, 2, 800);
  assert.equal(place.offset, 10);
  assert.equal(holdBy(place, { top: 60, height: 300 }, 100, 2, 800), -10);
});
