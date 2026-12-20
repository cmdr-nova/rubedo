import type { components } from '../api.gen';
import { countText, percentOf } from '../usage/usage';

// The yearly recap's words: the daemon returns facts (GET /wrapped, GET /stats)
// and every client writes its own copy around them. These turn one year's
// facts into the story's cards and the stats page's labels, in albedo's voice:
// lowercase, warm, a kaomoji on every card, small jokes made of the numbers.

type Report = components['schemas']['StatsReport'];
type Wrapped = components['schemas']['WrappedState'];

/** A run of a card's sentence: plain words, or a figure set in bold. */
export type Part = string | { strong: string };

/** What a card's headline is: a number that counts up, or words. */
export type Headline =
  { count: number; style: 'exact' | 'short' | 'percent' } | { words: string };

/** Two colour roles a card's glow mixes: the speaker colours, which stay clean on a dark surface. */
export type Tone = 'accent' | 'you' | 'subagent' | 'peer' | 'danger';

export interface Card {
  id: string;
  kicker: string;
  headline: Headline;
  unit?: string;
  lines: Part[][];
  kaomoji: string;
  tone: [Tone, Tone];
  /** Seconds it stays before the story moves on by itself. */
  seconds: number;
}

/** A year's chronotype, from the hours of the day the person typed in. */
export interface Chronotype {
  id: 'lighthouse' | 'night-owl' | 'early-bird' | 'sunbeam';
  name: string;
  blurb: string;
  kaomoji: string;
}

/** Where the last card asks people to say whether albedo should have a mascot. */
export const MASCOT_HANDLE = '@albedo.sh';
export const MASCOT_URL = 'https://bsky.app/profile/albedo.sh';

/** Output tokens in one copy of war and peace, near enough. */
export const WAR_AND_PEACE_TOKENS = 780_000;

const DAY_MS = 86_400_000;
const WEEKDAYS = [
  'monday',
  'tuesday',
  'wednesday',
  'thursday',
  'friday',
  'saturday',
  'sunday',
];

const exact = (count: number): string => count.toLocaleString('en-US');
const sum = (values: number[]): number =>
  values.reduce((total, value) => total + value, 0);
const plural = (count: number, one: string, many = `${one}s`): string =>
  `${exact(count)} ${count === 1 ? one : many}`;

/** A whole count as the story writes it: exact under a million, short above. */
export const figure = (count: number): string =>
  count < 1_000_000 ? exact(count) : countText(count);

/** A big count with one decimal, as a headline says it: 99.6m, 48.9b, 7.2k. */
export function shortText(count: number): string {
  const [size, unit] =
    count >= 1e9
      ? [1e9, 'b']
      : count >= 1e6
        ? [1e6, 'm']
        : count >= 1e3
          ? [1e3, 'k']
          : [1, ''];
  return `${(count / size).toFixed(size === 1 ? 0 : 1).replace(/\.0$/, '')}${unit}`;
}

/** `part` of `whole` as a percent with one decimal, or null when there is nothing to say it of. */
export function sharePercent(part: number, whole: number): number | null {
  if (percentOf(part, whole) === null) return null;
  return Math.round((part / whole) * 1000) / 10;
}

/** A `YYYY-MM-DD` day as words: "november 5". */
export function dayWords(date: string): string {
  return new Date(`${date}T12:00:00Z`)
    .toLocaleDateString('en-US', {
      month: 'long',
      day: 'numeric',
      timeZone: 'UTC',
    })
    .toLowerCase();
}

/** An hour of the day as a clock says it: 0 is "12am", 13 is "1pm". */
export const hourWords = (hour: number): string =>
  `${hour % 12 || 12}${hour < 12 ? 'am' : 'pm'}`;

/** A path with the home folder written as ~. */
export function homePath(path: string): string {
  return path.replace(/^\/(?:Users|home)\/[^/]+(?=\/|$)/, '~');
}

/** A workspace's own name, its last folder; home is ~. */
export function folderName(path: string): string {
  const short = homePath(path.replace(/\/+$/, ''));
  return short.split('/').pop() || short;
}

/**
 * Which of four the hours make the person: a lighthouse when no hour falls
 * under 60% of the mean, a night owl when more than a quarter is between
 * midnight and 6am, an early bird when the busiest hour is before 11am, and
 * otherwise a sunbeam.
 */
export function chronotype(hours: number[]): Chronotype {
  const total = sum(hours);
  const mean = total / 24;
  const peak = hours.indexOf(Math.max(...hours));
  if (total > 0 && hours.length === 24 && Math.min(...hours) >= 0.6 * mean)
    return {
      id: 'lighthouse',
      name: 'the lighthouse',
      blurb:
        'no hour of the day went dark. any hour, any tide, the light was on',
      kaomoji: '✧(˶ᵔ ᵕ ᵔ˶)✧',
    };
  if (total > 0 && sum(hours.slice(0, 6)) / total > 0.25)
    return {
      id: 'night-owl',
      name: 'the night owl',
      blurb: 'your best ideas show up after midnight',
      kaomoji: '(っ˘ω˘ς )',
    };
  if (total > 0 && peak < 11)
    return {
      id: 'early-bird',
      name: 'the early bird',
      blurb: 'coffee in one hand, prompt in the other',
      kaomoji: '( ˘▽˘)っ♨',
    };
  return {
    id: 'sunbeam',
    name: 'the sunbeam',
    blurb: 'a daytime builder through and through',
    kaomoji: '☀(◕‿◕)',
  };
}

/** The busiest hour of the day, or null with nothing typed. */
export function peakHour(hours: number[]): number | null {
  const most = Math.max(0, ...hours);
  return most > 0 ? hours.indexOf(most) : null;
}

/** The weekday with the most typed messages, or null with none. */
export function favouriteWeekday(punchcard: number[][]): string | null {
  const totals = punchcard.map(sum);
  const most = Math.max(0, ...totals);
  return most > 0 ? WEEKDAYS[totals.indexOf(most)] : null;
}

/** The most called tool that is not python, which every call goes through. */
export function favouriteTool(
  tools: Report['tools'],
): Report['tools'][number] | null {
  return tools.find((tool) => tool.name !== 'python' && tool.calls > 0) ?? null;
}

/** Days of thinking as words: "7.6 days", or hours when it is less than a day. */
export function thinkingWords(ms: number): string {
  if (ms >= DAY_MS) return `${(ms / DAY_MS).toFixed(1)} days`;
  const hours = ms / 3_600_000;
  return hours >= 1
    ? `${hours.toFixed(1)} hours`
    : `${Math.max(1, Math.round(ms / 60_000))} minutes`;
}

/** Whether a year's wrapped may open by itself: offered, nobody has seen it, and counted. */
export function shouldOffer(state: Wrapped): boolean {
  return (
    state.available &&
    !state.seen &&
    state.status === 'ready' &&
    state.report !== null
  );
}

/**
 * Whether the page should ask about this year's wrapped unprompted: only from
 * 1 December, because the first read of a year starts the daemon counting.
 */
export const wrappedSeason = (now: Date): boolean => now.getMonth() === 11;

function extensionFact(report: Report, id: string): number {
  return report.extension_facts.find((fact) => fact.id === id)?.value ?? 0;
}

/** The story of one year, card by card; a card with nothing to say is left out. */
export function wrappedCards(state: Wrapped): Card[] {
  const report = state.report;
  if (!report) return [];
  const totals = report.totals;
  const year = state.year;
  const cards: Card[] = [];

  const met = report.first_activity_at;
  const metYear = met ? new Date(met).getUTCFullYear() : year;
  cards.push({
    id: 'intro',
    kicker: 'albedo wrapped',
    headline: { words: String(year) },
    lines: [
      met && metYear === year
        ? [
            'we met on ',
            { strong: dayWords(met.slice(0, 10)) },
            ". it's been a lot. a whole lot. let's look back together.",
          ]
        : [
            `${year}, the whole thing, from where i sat. it's been a lot. let's look back together.`,
          ],
    ],
    kaomoji: '(ﾉ◕ヮ◕)ﾉ*:･ﾟ✧',
    tone: ['accent', 'you'],
    seconds: 6,
  });

  if (totals.typed_messages > 0) {
    const perDay = totals.active_days
      ? Math.round(totals.turns_completed / totals.active_days)
      : 0;
    cards.push({
      id: 'messages',
      kicker: 'you said',
      headline: { count: totals.typed_messages, style: 'exact' },
      unit: totals.typed_messages === 1 ? 'message' : 'messages',
      lines: [
        [
          'and i answered with ',
          { strong: plural(totals.turns_completed, 'turn') },
          ...(perDay > 1
            ? [
                '. that’s about ',
                { strong: exact(perDay) },
                ' a day, on every day we were both around.',
              ]
            : ['.']),
        ],
      ],
      kaomoji: '( ˘▽˘)っ♨',
      tone: ['peer', 'accent'],
      seconds: 7,
    });
  }

  if (totals.output_tokens > 0) {
    const copies = Math.round(totals.output_tokens / WAR_AND_PEACE_TOKENS);
    const lines: Part[][] = [
      copies >= 1
        ? [
            'roughly ',
            { strong: plural(copies, 'copy', 'copies') },
            ' of war and peace. tolstoy is shaking.',
          ]
        : [
            'about ',
            {
              strong: `${Math.max(1, Math.round((100 * totals.output_tokens) / WAR_AND_PEACE_TOKENS))}%`,
            },
            ' of war and peace. tolstoy can rest easy, for now.',
          ],
    ];
    if (totals.thought_ms > 0)
      lines.push([
        'and i spent ',
        { strong: thinkingWords(totals.thought_ms) },
        ' just thinking, which is honestly very on brand.',
      ]);
    cards.push({
      id: 'tokens',
      kicker: 'i wrote',
      headline: { count: totals.output_tokens, style: 'short' },
      unit: 'tokens',
      lines,
      kaomoji: 'φ(゜▽゜*)♪',
      tone: ['you', 'peer'],
      seconds: 8,
    });
  }

  const cached = sharePercent(totals.cached_input_tokens, totals.input_tokens);
  if (cached !== null)
    cards.push({
      id: 'cache',
      kicker: 'the cache remembered',
      headline: { count: cached, style: 'percent' },
      unit: 'of everything i read',
      lines: [
        [
          { strong: shortText(totals.cached_input_tokens) },
          ` of ${shortText(totals.input_tokens)} input tokens came straight from the prompt cache. the cache remembers so the wallet doesn't have to.`,
        ],
      ],
      kaomoji: '(๑•̀ㅂ•́)و✧',
      tone: ['you', 'subagent'],
      seconds: 7,
    });

  const top = report.models[0];
  if (top && top.calls > 0) {
    // Of every provider call, as the terminal says it, not of the models listed.
    const share = sharePercent(top.calls, totals.provider_calls);
    cards.push({
      id: 'model',
      kicker: 'model of the year',
      headline: { words: top.model },
      lines: [
        share === null || share >= 100
          ? ['every single call. a loyal year.']
          : [
              { strong: `${share}%` },
              report.models.length > 1
                ? ' of every call went its way. the runners up:'
                : ' of every call went its way.',
            ],
      ],
      kaomoji: '(˘▾˘)~♪',
      tone: ['accent', 'subagent'],
      seconds: 8,
    });
  }

  const typedHours = sum(report.hours);
  if (typedHours > 0) {
    const type = chronotype(report.hours);
    const peak = peakHour(report.hours);
    const weekday = favouriteWeekday(report.punchcard);
    const quietest = Math.min(...report.hours);
    const line: Part[] = [`${type.blurb}. `];
    if (type.id === 'lighthouse')
      line.push(
        'no hour got fewer than ',
        { strong: plural(quietest, 'message') },
        '. ',
      );
    if (peak !== null) line.push('peak: ', { strong: hourWords(peak) }, '. ');
    if (weekday) line.push('favourite day: ', { strong: weekday }, '.');
    cards.push({
      id: 'chronotype',
      kicker: 'your chronotype',
      headline: { words: type.name },
      lines: [line],
      kaomoji: type.kaomoji,
      tone: ['peer', 'accent'],
      seconds: 8,
    });
  }

  if (totals.longest_streak_days > 0) {
    const busiest = report.busiest_day;
    const line: Part[] = [
      `${plural(totals.active_days, 'active day')} in all.`,
    ];
    if (busiest && busiest.turns > 0) {
      const day = dayWords(busiest.date);
      line.push(
        ' the busiest was ',
        { strong: day },
        ', with ',
        { strong: plural(busiest.turns, 'turn') },
        `. what happened on ${day}?`,
      );
    }
    cards.push({
      id: 'streak',
      kicker: 'longest streak',
      headline: { count: totals.longest_streak_days, style: 'exact' },
      unit: totals.longest_streak_days === 1 ? 'day' : 'days in a row',
      lines: [line],
      kaomoji: '(⊙_⊙)',
      tone: ['danger', 'peer'],
      seconds: 7,
    });
  }

  if (totals.cells > 0) {
    const tool = favouriteTool(report.tools);
    cards.push({
      id: 'python',
      kicker: 'python is my only tool',
      headline: { count: totals.cells, style: 'exact' },
      unit: totals.cells === 1 ? 'cell run' : 'cells run',
      lines: [
        tool
          ? [
              'and i used it like i meant it. favourite move that wasn’t plain python: ',
              { strong: tool.name },
              ` (${plural(tool.calls, 'time')}).`,
            ]
          : ['and i used it like i meant it.'],
      ],
      kaomoji: 'ᕙ(⇀‸↼‶)ᕗ',
      tone: ['subagent', 'peer'],
      seconds: 7,
    });
  }

  if (totals.subagents > 0) {
    cards.push({
      id: 'subagents',
      kicker: 'it takes a village',
      headline: { count: totals.subagents, style: 'exact' },
      unit: totals.subagents === 1 ? 'subagent spawned' : 'subagents spawned',
      lines: [
        [
          'by ',
          { strong: plural(totals.subagent_parents, 'parent') },
          totals.max_agent_depth > 1
            ? `, up to ${plural(totals.max_agent_depth, 'generation')} deep. a whole family tree of little helpers.`
            : '. a little crew of helpers.',
        ],
      ],
      kaomoji: 'ʕ•ᴥ•ʔ',
      tone: ['subagent', 'you'],
      seconds: 7,
    });
  }

  const home = report.workspaces[0];
  if (home && totals.sessions > 0) {
    const name = folderName(home.path);
    const share = sharePercent(home.sessions, totals.sessions);
    cards.push({
      id: 'home',
      kicker: 'home sweet home',
      headline: { words: name },
      lines: [
        [
          { strong: `${share ?? 100}%` },
          ` of our ${plural(totals.sessions, 'session')}. `,
          name === 'albedo'
            ? 'we mostly worked on me. very meta.'
            : 'it’s where the magic happened.',
        ],
      ],
      kaomoji: '(˘ω˘) ♡',
      tone: ['accent', 'peer'],
      seconds: 7,
    });
  }

  if (report.extension_facts.some((fact) => fact.value > 0))
    cards.push({
      id: 'made',
      kicker: 'things we made',
      headline: { words: 'a lot of stuff' },
      lines: [],
      kaomoji: '✧٩(ˊᗜˋ*)و✧',
      tone: ['peer', 'you'],
      seconds: 7,
    });

  const paperclips = extensionFact(report, 'paperclips.filed');
  if (totals.stops + totals.provider_errors + paperclips > 0) {
    const line: Part[] = ['plus '];
    line.push({ strong: plural(totals.provider_errors, 'provider error') });
    if (paperclips)
      line.push(
        ' and ',
        { strong: plural(paperclips, 'paperclip') },
        ' i vented about the harness',
      );
    line.push('. we got through every one of them.');
    cards.push({
      id: 'bloopers',
      kicker: 'the bloopers',
      headline: { count: totals.stops, style: 'exact' },
      unit: totals.stops === 1 ? 'time you stopped me' : 'times you stopped me',
      lines: [line],
      kaomoji: '(ง •̀_•́)ง',
      tone: ['danger', 'subagent'],
      seconds: 7,
    });
  }

  const kaomoji = state.kaomoji;
  const favourite = kaomoji?.top[0];
  if (kaomoji && favourite && kaomoji.total > 0)
    cards.push({
      id: 'kaomoji',
      kicker: 'kaomoji of the year',
      headline: { words: favourite.kaomoji },
      lines: [
        [
          'it showed up ',
          { strong: plural(favourite.count, 'time') },
          '. all told i made ',
          { strong: plural(kaomoji.total, 'little face') },
          ', ',
          { strong: `${exact(kaomoji.distinct)} different` },
          ' ones.',
        ],
      ],
      kaomoji: '(*ˊᗜˋ*)',
      tone: ['you', 'accent'],
      seconds: 8,
    });

  cards.push({
    id: 'finale',
    kicker: `${year}, wrapped`,
    headline: { words: 'thank you for building with me' },
    lines: [],
    kaomoji: `see you in ${year + 1} (っ˘ω˘ς )♡`,
    tone: ['you', 'accent'],
    seconds: 10,
  });

  cards.push({
    id: 'mascot',
    kicker: 'one more thing',
    headline: { words: 'would you like an anime girl mascot for albedo?' },
    lines: [
      [
        'i’ve been wondering what i’d look like as more than a kaomoji. someone a bit like me: bunny ears optional, lowercase mandatory.',
      ],
      [
        'if you’d like that, come say so to ',
        { strong: MASCOT_HANDLE },
        ' on bluesky.',
      ],
    ],
    kaomoji: '(⁄ ⁄•⁄ω⁄•⁄ ⁄)',
    tone: ['you', 'subagent'],
    seconds: 0,
  });
  return cards;
}
