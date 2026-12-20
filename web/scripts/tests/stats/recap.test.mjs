// The yearly recap's words come from these: a chronotype named by the wrong
// rule, a card for a fact that is zero, or a wrapped that opens by itself
// when it should not shows only in December against a year of history.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const read = async (path) =>
  stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${path}`, import.meta.url),
      'utf8',
    ),
  );
const usage = moduleURL(await read('usage/usage.ts'));
const {
  chronotype,
  dayWords,
  favouriteTool,
  favouriteWeekday,
  folderName,
  homePath,
  hourWords,
  shortText,
  shouldOffer,
  thinkingWords,
  wrappedCards,
  wrappedSeason,
} = await import(
  moduleURL(
    (await read('stats/recap.ts')).replace("'../usage/usage'", `'${usage}'`),
  )
);

const flat = (level) => Array.from({ length: 24 }, () => level);

function report(totals = {}, extra = {}) {
  return {
    generated_at: '2026-12-20T07:45:00Z',
    utc_offset_minutes: -300,
    year: 2026,
    first_activity_at: '2026-10-03T23:31:13Z',
    totals: {
      sessions: 10,
      typed_messages: 40,
      turns_completed: 80,
      turns_failed: 1,
      turns_interrupted: 2,
      turns_abandoned: 0,
      stops: 3,
      cells: 500,
      tool_calls: 520,
      subagents: 0,
      subagent_parents: 0,
      max_agent_depth: 0,
      thought_ms: 0,
      active_days: 20,
      longest_streak_days: 4,
      provider_calls: 600,
      provider_errors: 5,
      input_tokens: 1000,
      cached_input_tokens: 900,
      output_tokens: 2_000_000,
      reasoning_tokens: 0,
      ...totals,
    },
    longest_streak: null,
    busiest_day: { date: '2026-11-05', turns: 30, typed_messages: 9 },
    days: [],
    hours: flat(10),
    punchcard: Array.from({ length: 7 }, () => flat(1)),
    models: [
      { model: 'claude-opus-5-5', calls: 600, output_tokens: 2_000_000 },
    ],
    workspaces: [{ path: '/Users/ana/Developer/albedo', sessions: 7 }],
    tools: [
      { name: 'python', calls: 500 },
      { name: 'web_search', calls: 20 },
    ],
    longest_sessions: [],
    extension_facts: [],
    ...extra,
  };
}
const wrapped = (extra = {}) => ({
  year: 2026,
  status: 'ready',
  available: true,
  seen: false,
  seen_at: null,
  computed_at: '2026-12-20T07:45:00Z',
  report: report(),
  kaomoji: null,
  failure: null,
  ...extra,
});

test('the chronotype rules are tried in order: lighthouse, night owl, early bird, sunbeam', () => {
  assert.equal(chronotype(flat(10)).id, 'lighthouse');
  // One quiet hour, under 60% of the mean, and it is no longer a lighthouse.
  const quiet = flat(10);
  quiet[3] = 5;
  quiet[15] = 12;
  assert.equal(chronotype(quiet).id, 'sunbeam');
  const owl = flat(2);
  for (const hour of [0, 1, 2, 3, 4, 5]) owl[hour] = 12;
  assert.equal(chronotype(owl).id, 'night-owl');
  const bird = flat(2);
  bird[9] = 40;
  assert.equal(chronotype(bird).id, 'early-bird');
  const day = flat(2);
  day[15] = 40;
  assert.equal(chronotype(day).id, 'sunbeam');
  assert.equal(chronotype(flat(0)).id, 'sunbeam');
});

test('days, hours, paths and sizes are written the way the cards say them', () => {
  assert.equal(dayWords('2026-11-05'), 'november 5');
  assert.equal(dayWords('2026-01-01'), 'january 1');
  assert.deepEqual([0, 9, 12, 17].map(hourWords), [
    '12am',
    '9am',
    '12pm',
    '5pm',
  ]);
  assert.equal(homePath('/Users/ana/Developer/albedo'), '~/Developer/albedo');
  assert.equal(homePath('/home/ana'), '~');
  assert.equal(homePath('/tmp/apaste'), '/tmp/apaste');
  assert.equal(folderName('/Users/ana/Developer/albedo/'), 'albedo');
  assert.equal(folderName('/Users/ana'), '~');
  assert.equal(shortText(99_563_498), '99.6m');
  assert.equal(shortText(48_031_768_825), '48b');
  assert.equal(shortText(980), '980');
  assert.equal(thinkingWords(659_018_471), '7.6 days');
  assert.equal(thinkingWords(5_400_000), '1.5 hours');
  assert.equal(thinkingWords(90_000), '2 minutes');
});

test('favourites skip python and empty rows', () => {
  assert.equal(favouriteTool(report().tools).name, 'web_search');
  assert.equal(favouriteTool([{ name: 'python', calls: 9 }]), null);
  const card = Array.from({ length: 7 }, () => flat(0));
  assert.equal(favouriteWeekday(card), null);
  card[2][3] = 5;
  assert.equal(favouriteWeekday(card), 'wednesday');
});

test('a year opens by itself only when offered, unseen and counted', () => {
  assert.equal(shouldOffer(wrapped()), true);
  assert.equal(shouldOffer(wrapped({ seen: true })), false);
  assert.equal(shouldOffer(wrapped({ available: false })), false);
  assert.equal(shouldOffer(wrapped({ status: 'computing' })), false);
  assert.equal(shouldOffer(wrapped({ report: null })), false);
  assert.equal(wrappedSeason(new Date(2026, 11, 1)), true);
  assert.equal(wrappedSeason(new Date(2026, 10, 30, 23, 59)), false);
});

test('the story leaves out cards with nothing to say and always ends on the question', () => {
  const ids = wrappedCards(wrapped()).map((card) => card.id);
  assert.deepEqual(ids, [
    'intro',
    'messages',
    'tokens',
    'cache',
    'model',
    'chronotype',
    'streak',
    'python',
    'home',
    'bloopers',
    'finale',
    'mascot',
  ]);
  const busy = wrappedCards(
    wrapped({
      report: report(
        { subagents: 3, subagent_parents: 1, max_agent_depth: 2 },
        {
          extension_facts: [
            {
              extension: 'paperclips',
              id: 'paperclips.filed',
              label: 'paperclips filed',
              value: 4,
            },
          ],
        },
      ),
      kaomoji: {
        total: 9,
        distinct: 2,
        top: [{ kaomoji: '(˶ᵔ ᵕ ᵔ˶)', count: 7 }],
      },
    }),
  ).map((card) => card.id);
  for (const id of ['subagents', 'made', 'kaomoji'])
    assert.ok(busy.includes(id), id);
  assert.ok(busy.indexOf('kaomoji') > busy.indexOf('bloopers'));
  assert.deepEqual(busy.slice(-2), ['finale', 'mascot']);
  assert.deepEqual(wrappedCards(wrapped({ report: null })), []);
});

test('the jokes are made of the numbers', () => {
  const words = (card) =>
    card.lines
      .flat()
      .map((part) => (typeof part === 'string' ? part : part.strong))
      .join('');
  const cards = wrappedCards(
    wrapped({
      report: report({ output_tokens: 99_563_498, thought_ms: 659_018_471 }),
    }),
  );
  const tokens = cards.find((card) => card.id === 'tokens');
  assert.match(words(tokens), /128 copies of war and peace/);
  assert.match(words(tokens), /7\.6 days just thinking/);
  const cache = cards.find((card) => card.id === 'cache');
  assert.deepEqual(cache.headline, { count: 90, style: 'percent' });
  const streak = cards.find((card) => card.id === 'streak');
  assert.match(words(streak), /what happened on november 5\?/);
  // A model's share is of every provider call, as the terminal says it.
  const model = cards.find((card) => card.id === 'model');
  assert.equal(words(model), 'every single call. a loyal year.');
  const opus = wrappedCards(
    wrapped({
      report: report(
        { provider_calls: 161_712 },
        {
          models: [
            { model: 'claude-opus-5-5', calls: 95_537, output_tokens: 1 },
            { model: 'gpt-6.1-sol', calls: 12_231, output_tokens: 1 },
          ],
        },
      ),
    }),
  ).find((card) => card.id === 'model');
  assert.match(words(opus), /^59\.1% of every call/);
  const home = cards.find((card) => card.id === 'home');
  assert.match(words(home), /very meta/);
  // Every card wears a kaomoji, and every word is lowercase.
  for (const card of cards) {
    assert.ok(card.kaomoji, card.id);
    assert.equal(words(card), words(card).toLowerCase(), card.id);
  }
});
