import assert from 'node:assert/strict';
import test from 'node:test';
import { check, fc } from '../../../web/scripts/property.mjs';
import {
  BridgeError,
  eventFrame,
  imagesOmitted,
  textTruncated,
  within,
} from '../bridge.mjs';

// Mostly astral text, so cuts land between the halves of a surrogate pair.
const astral = fc
  .array(fc.constantFrom('😀', '𝄞', 'a', 'é', '\n'), {
    maxLength: 400,
    size: 'max',
  })
  .map((characters) => characters.join(''));

const message = fc.record({
  // Control characters escape to six bytes each in JSON.
  guid: fc.oneof(
    fc.string({ minLength: 1, maxLength: 12 }),
    fc.string({ unit: 'binary', minLength: 1, maxLength: 80 }),
  ),
  text: fc.oneof(
    fc.string({ unit: 'binary', maxLength: 400, size: 'max' }),
    astral,
  ),
  images: fc.array(fc.base64String({ maxLength: 300, size: 'max' }), {
    maxLength: 3,
  }),
});

// The notes before the caption, and the caption.
function parts(text) {
  const notes = [];
  let rest = text;
  for (const note of [imagesOmitted, textTruncated]) {
    if (rest === note || rest.startsWith(`${note}\n`)) {
      notes.push(note);
      rest = rest.slice(note.length + 1);
    }
  }
  return { notes, caption: rest };
}

test('event frames fit every limit and say what they dropped', () => {
  let cut = 0;
  let astralCut = 0;
  let lostGuid = 0;
  let lostFrame = 0;
  check(
    fc.property(
      fc.nat(1_000_000),
      fc.option(message, { nil: null }),
      // From just above a lost frame, so some messages fit no cut.
      fc.oneof(
        fc.integer({ min: 96, max: 400 }),
        fc.integer({ min: 256, max: 2000 }),
      ),
      // Above the two notes together, as the real limit is.
      fc.integer({ min: 128, max: 1000 }),
      fc.integer({ min: 4, max: 64 }),
      (sequence, sent, frameLimit, textLimit, guidLimit) => {
        const line = eventFrame(sequence, sent, {
          frame: frameLimit,
          text: textLimit,
          guid: guidLimit,
        });
        const whole = JSON.stringify({
          type: 'event',
          sequence,
          message: sent,
        });
        const frame = JSON.parse(line);
        assert.equal(frame.type, 'event');
        assert.equal(frame.sequence, sequence);
        assert.ok(Buffer.byteLength(line) <= frameLimit);
        const guidFits =
          sent === null ||
          (sent.guid.isWellFormed() &&
            Buffer.byteLength(sent.guid) <= guidLimit);
        if (frame.lost) {
          // Only a message the daemon would refuse, or one whose smallest
          // cut is still over the frame limit, is lost.
          assert.equal(frame.message, null);
          assert.notEqual(sent, null);
          if (guidFits) {
            const notes = [
              sent.images.length ? imagesOmitted : '',
              sent.text ? textTruncated : '',
            ].filter(Boolean);
            const smallest = JSON.stringify({
              type: 'event',
              sequence,
              message: { ...sent, images: [], text: notes.join('\n') },
            });
            assert.ok(Buffer.byteLength(smallest) > frameLimit);
            lostFrame += 1;
          } else {
            lostGuid += 1;
          }
          return;
        }
        assert.ok(guidFits);
        if (
          Buffer.byteLength(whole) <= frameLimit &&
          Buffer.byteLength(sent?.text ?? '') <= textLimit
        ) {
          assert.equal(line, whole);
          return;
        }
        assert.ok(Buffer.byteLength(frame.message.text) <= textLimit);
        assert.equal(frame.message.guid, sent.guid);
        if (sent.text.isWellFormed())
          assert.ok(frame.message.text.isWellFormed());
        const { notes, caption } = parts(frame.message.text);
        // What survives is the start of the caption, never altered text, and
        // each loss is noted.
        assert.ok(sent.text.startsWith(caption));
        assert.equal(caption !== sent.text, notes.includes(textTruncated));
        const kept = frame.message.images;
        assert.equal(
          kept.length === 0 && sent.images.length > 0,
          notes.includes(imagesOmitted),
        );
        if (kept.length) assert.deepEqual(kept, sent.images);
        if (caption !== sent.text) {
          cut += 1;
          if (/^[\uD800-\uDBFF]/.test(sent.text.slice(caption.length)))
            astralCut += 1;
        }
      },
    ),
  );
  // The generators must reach cuts, and cuts at an astral character.
  assert.ok(cut > 0);
  assert.ok(astralCut > 0);
  // And losses of both kinds.
  assert.ok(lostGuid > 0);
  assert.ok(lostFrame > 0);
});

// A lost acknowledgement or a stalled replay must end the helper, so the
// daemon restarts it, rather than wait forever.
test(
  'a deadline fails a promise that does not settle in time',
  { timeout: 5000 },
  async () => {
    await check(
      fc.asyncProperty(
        fc.integer({ min: 1, max: 20 }),
        fc.boolean(),
        async (ms, settles) => {
          const promise = settles ? Promise.resolve(ms) : new Promise(() => {});
          if (settles)
            assert.equal(await within(() => promise, 1000, 'late'), ms);
          else
            await assert.rejects(
              within(() => promise, ms, 'late'),
              BridgeError,
            );
        },
      ),
      20,
    );
  },
);

test('a late completion cannot beat a queued deadline callback', async () => {
  await assert.rejects(
    within(
      () => {
        const afterDeadline = performance.now() + 10;
        while (performance.now() < afterDeadline) {
          // Model synchronous work delaying the timer callback.
        }
        return Promise.resolve();
      },
      5,
      'late',
    ),
    { message: 'late' },
  );
});
