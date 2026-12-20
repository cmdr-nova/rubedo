// What /stats and /wrapped answer in the guide: one real year of albedo,
// with the kaomoji counts made up.
import type { components } from '../../src/lib/api.gen';

type Schema = components['schemas'];

export const stats: Schema['StatsReport'] = {
  generated_at: '2026-12-20T07:45:00Z',
  utc_offset_minutes: -300,
  year: 2026,
  first_activity_at: '2026-10-03T23:31:13Z',
  totals: {
    sessions: 1414,
    typed_messages: 7207,
    turns_completed: 15424,
    turns_failed: 458,
    turns_interrupted: 399,
    turns_abandoned: 63,
    stops: 214,
    cells: 150167,
    tool_calls: 161660,
    subagents: 914,
    subagent_parents: 120,
    max_agent_depth: 3,
    thought_ms: 659018471,
    active_days: 75,
    longest_streak_days: 59,
    provider_calls: 161712,
    provider_errors: 1738,
    input_tokens: 48932252150,
    cached_input_tokens: 48031768825,
    output_tokens: 99563498,
    reasoning_tokens: 8494152,
  },
  longest_streak: {
    start: '2026-10-03',
    end: '2026-11-30',
  },
  busiest_day: {
    date: '2026-11-05',
    turns: 902,
    typed_messages: 158,
  },
  days: [
    {
      date: '2026-10-03',
      turns: 117,
      typed_messages: 229,
    },
    {
      date: '2026-10-04',
      turns: 168,
      typed_messages: 125,
    },
    {
      date: '2026-10-05',
      turns: 320,
      typed_messages: 191,
    },
    {
      date: '2026-10-06',
      turns: 189,
      typed_messages: 170,
    },
    {
      date: '2026-10-07',
      turns: 358,
      typed_messages: 297,
    },
    {
      date: '2026-10-08',
      turns: 523,
      typed_messages: 372,
    },
    {
      date: '2026-10-09',
      turns: 125,
      typed_messages: 80,
    },
    {
      date: '2026-10-10',
      turns: 244,
      typed_messages: 137,
    },
    {
      date: '2026-10-11',
      turns: 73,
      typed_messages: 51,
    },
    {
      date: '2026-10-12',
      turns: 97,
      typed_messages: 78,
    },
    {
      date: '2026-10-13',
      turns: 487,
      typed_messages: 128,
    },
    {
      date: '2026-10-14',
      turns: 400,
      typed_messages: 229,
    },
    {
      date: '2026-10-15',
      turns: 217,
      typed_messages: 121,
    },
    {
      date: '2026-10-16',
      turns: 459,
      typed_messages: 236,
    },
    {
      date: '2026-10-17',
      turns: 349,
      typed_messages: 174,
    },
    {
      date: '2026-10-18',
      turns: 220,
      typed_messages: 122,
    },
    {
      date: '2026-10-19',
      turns: 113,
      typed_messages: 107,
    },
    {
      date: '2026-10-20',
      turns: 178,
      typed_messages: 37,
    },
    {
      date: '2026-10-21',
      turns: 316,
      typed_messages: 126,
    },
    {
      date: '2026-10-22',
      turns: 120,
      typed_messages: 56,
    },
    {
      date: '2026-10-23',
      turns: 317,
      typed_messages: 104,
    },
    {
      date: '2026-10-24',
      turns: 209,
      typed_messages: 63,
    },
    {
      date: '2026-10-25',
      turns: 132,
      typed_messages: 30,
    },
    {
      date: '2026-10-26',
      turns: 103,
      typed_messages: 10,
    },
    {
      date: '2026-10-27',
      turns: 467,
      typed_messages: 171,
    },
    {
      date: '2026-10-28',
      turns: 324,
      typed_messages: 118,
    },
    {
      date: '2026-10-29',
      turns: 580,
      typed_messages: 65,
    },
    {
      date: '2026-10-30',
      turns: 715,
      typed_messages: 147,
    },
    {
      date: '2026-10-31',
      turns: 294,
      typed_messages: 48,
    },
    {
      date: '2026-11-01',
      turns: 579,
      typed_messages: 204,
    },
    {
      date: '2026-11-02',
      turns: 684,
      typed_messages: 294,
    },
    {
      date: '2026-11-03',
      turns: 450,
      typed_messages: 106,
    },
    {
      date: '2026-11-04',
      turns: 406,
      typed_messages: 107,
    },
    {
      date: '2026-11-05',
      turns: 902,
      typed_messages: 158,
    },
    {
      date: '2026-11-06',
      turns: 201,
      typed_messages: 23,
    },
    {
      date: '2026-11-07',
      turns: 221,
      typed_messages: 46,
    },
    {
      date: '2026-11-08',
      turns: 36,
      typed_messages: 33,
    },
    {
      date: '2026-11-09',
      turns: 11,
      typed_messages: 10,
    },
    {
      date: '2026-11-10',
      turns: 35,
      typed_messages: 29,
    },
    {
      date: '2026-11-11',
      turns: 41,
      typed_messages: 25,
    },
    {
      date: '2026-11-12',
      turns: 199,
      typed_messages: 96,
    },
    {
      date: '2026-11-13',
      turns: 454,
      typed_messages: 86,
    },
    {
      date: '2026-11-14',
      turns: 98,
      typed_messages: 67,
    },
    {
      date: '2026-11-15',
      turns: 90,
      typed_messages: 72,
    },
    {
      date: '2026-11-16',
      turns: 139,
      typed_messages: 31,
    },
    {
      date: '2026-11-17',
      turns: 40,
      typed_messages: 39,
    },
    {
      date: '2026-11-18',
      turns: 551,
      typed_messages: 162,
    },
    {
      date: '2026-11-19',
      turns: 306,
      typed_messages: 54,
    },
    {
      date: '2026-11-20',
      turns: 116,
      typed_messages: 24,
    },
    {
      date: '2026-11-21',
      turns: 1,
      typed_messages: 1,
    },
    {
      date: '2026-11-22',
      turns: 63,
      typed_messages: 20,
    },
    {
      date: '2026-11-23',
      turns: 54,
      typed_messages: 37,
    },
    {
      date: '2026-11-24',
      turns: 23,
      typed_messages: 15,
    },
    {
      date: '2026-11-25',
      turns: 2,
      typed_messages: 2,
    },
    {
      date: '2026-11-26',
      turns: 49,
      typed_messages: 21,
    },
    {
      date: '2026-11-27',
      turns: 2,
      typed_messages: 2,
    },
    {
      date: '2026-11-28',
      turns: 25,
      typed_messages: 29,
    },
    {
      date: '2026-11-29',
      turns: 83,
      typed_messages: 78,
    },
    {
      date: '2026-11-30',
      turns: 1,
      typed_messages: 1,
    },
    {
      date: '2026-12-02',
      turns: 13,
      typed_messages: 12,
    },
    {
      date: '2026-12-03',
      turns: 56,
      typed_messages: 48,
    },
    {
      date: '2026-12-04',
      turns: 355,
      typed_messages: 85,
    },
    {
      date: '2026-12-05',
      turns: 233,
      typed_messages: 49,
    },
    {
      date: '2026-12-06',
      turns: 510,
      typed_messages: 101,
    },
    {
      date: '2026-12-07',
      turns: 133,
      typed_messages: 22,
    },
    {
      date: '2026-12-09',
      turns: 62,
      typed_messages: 4,
    },
    {
      date: '2026-12-10',
      turns: 11,
      typed_messages: 1,
    },
    {
      date: '2026-12-12',
      turns: 51,
      typed_messages: 15,
    },
    {
      date: '2026-12-13',
      turns: 202,
      typed_messages: 33,
    },
    {
      date: '2026-12-14',
      turns: 313,
      typed_messages: 132,
    },
    {
      date: '2026-12-15',
      turns: 3,
      typed_messages: 1,
    },
    {
      date: '2026-12-17',
      turns: 61,
      typed_messages: 45,
    },
    {
      date: '2026-12-18',
      turns: 9,
      typed_messages: 4,
    },
    {
      date: '2026-12-19',
      turns: 191,
      typed_messages: 50,
    },
    {
      date: '2026-12-20',
      turns: 68,
      typed_messages: 20,
    },
  ],
  hours: [
    255, 343, 327, 277, 363, 302, 357, 279, 251, 239, 232, 220, 319, 320, 273,
    238, 368, 405, 330, 349, 360, 278, 237, 275,
  ],
  punchcard: [
    [
      27, 29, 49, 21, 19, 35, 50, 70, 75, 59, 31, 16, 59, 51, 29, 32, 43, 79,
      63, 50, 59, 38, 15, 32,
    ],
    [
      29, 31, 25, 33, 55, 19, 56, 34, 16, 27, 51, 49, 31, 31, 10, 29, 80, 74,
      32, 21, 22, 26, 39, 49,
    ],
    [
      64, 107, 88, 64, 87, 53, 78, 37, 16, 3, 13, 13, 33, 78, 47, 27, 54, 47,
      47, 81, 83, 52, 52, 34,
    ],
    [
      30, 43, 52, 36, 47, 42, 24, 17, 23, 32, 26, 27, 50, 36, 61, 65, 63, 98,
      61, 83, 86, 71, 33, 69,
    ],
    [
      24, 55, 42, 41, 29, 27, 49, 13, 36, 25, 60, 41, 22, 17, 16, 17, 73, 50,
      37, 38, 59, 39, 54, 25,
    ],
    [
      18, 45, 48, 50, 73, 64, 38, 24, 13, 21, 28, 58, 80, 67, 59, 36, 24, 18,
      22, 25, 17, 33, 41, 52,
    ],
    [
      63, 33, 23, 32, 53, 62, 62, 84, 72, 72, 23, 16, 44, 40, 51, 32, 31, 39,
      68, 51, 34, 19, 3, 14,
    ],
  ],
  models: [
    {
      model: 'claude-opus-5-5',
      calls: 95537,
      output_tokens: 60093611,
    },
    {
      model: 'claude-sonnet-5-5',
      calls: 13830,
      output_tokens: 10293697,
    },
    {
      model: 'gpt-6.1-sol',
      calls: 12231,
      output_tokens: 5897952,
    },
    {
      model: 'gpt-5.6-luna',
      calls: 9881,
      output_tokens: 2718822,
    },
    {
      model: 'claude-fable-5-2',
      calls: 8118,
      output_tokens: 7599676,
    },
    {
      model: 'gemini-3.8-flash',
      calls: 6058,
      output_tokens: 2193797,
    },
    {
      model: 'gpt-6-luna',
      calls: 2161,
      output_tokens: 555919,
    },
    {
      model: 'glm-5.3',
      calls: 2007,
      output_tokens: 2077491,
    },
  ],
  workspaces: [
    {
      path: '/Users/ana/Developer/albedo',
      sessions: 993,
    },
    {
      path: '/Users/ana/Developer/wisp.place-monorepo',
      sessions: 135,
    },
    {
      path: '/Users/ana/fleet',
      sessions: 49,
    },
    {
      path: '/Users/ana',
      sessions: 42,
    },
    {
      path: '/Users/ana/Developer/niri',
      sessions: 15,
    },
    {
      path: '/tmp/apaste',
      sessions: 11,
    },
  ],
  tools: [
    {
      name: 'python',
      calls: 160260,
    },
    {
      name: 'web_search',
      calls: 419,
    },
    {
      name: 'web_contents',
      calls: 186,
    },
    {
      name: 'transcript_grep',
      calls: 162,
    },
    {
      name: 'web_extract',
      calls: 122,
    },
    {
      name: 'discord.send',
      calls: 78,
    },
  ],
  longest_sessions: [
    {
      id: '01a0fcea-2b00-7000-8000-000000000001',
      title: 'box is rebooting',
      created_at: '2026-10-12T03:00:00Z',
      rows: 19046,
    },
    {
      id: '01a0fcea-2b00-7000-8000-000000000002',
      title: 'Engine Pinning Support Origins',
      created_at: '2026-11-02T18:00:00Z',
      rows: 16315,
    },
  ],
  extension_facts: [
    {
      extension: 'artifacts',
      id: 'artifacts.created',
      label: 'artifacts made',
      value: 60,
    },
    {
      extension: 'artifacts',
      id: 'artifacts.versions',
      label: 'artifact versions',
      value: 245,
    },
    {
      extension: 'checklist',
      id: 'checklist.checked',
      label: 'checklist items checked',
      value: 453,
    },
    {
      extension: 'paperclips',
      id: 'paperclips.filed',
      label: 'paperclips filed',
      value: 77,
    },
    {
      extension: 'paperclips',
      id: 'paperclips.resolved',
      label: 'paperclips resolved',
      value: 29,
    },
    {
      extension: 'questions',
      id: 'questions.asked',
      label: 'question sets asked',
      value: 34,
    },
  ],
  progress: null,
};

export const wrapped: Schema['WrappedState'] = {
  year: 2026,
  status: 'ready',
  available: true,
  seen: false,
  seen_at: null,
  computed_at: '2026-12-20T07:45:00Z',
  report: stats,
  kaomoji: {
    total: 4812,
    distinct: 311,
    top: [
      {
        kaomoji: '(˶ᵔ ᵕ ᵔ˶)',
        count: 402,
      },
      {
        kaomoji: '(｡•̀ᴗ-)✧',
        count: 288,
      },
      {
        kaomoji: '(っ˘ω˘ς )',
        count: 201,
      },
      {
        kaomoji: 'ʕ•ᴥ•ʔ',
        count: 117,
      },
      {
        kaomoji: '(ง •̀_•́)ง',
        count: 96,
      },
    ],
  },
  failure: null,
  progress: null,
};

// A first count after an upgrade, played out from when a scene starts it:
// gathering older history, then counting kaomoji, then ready.
const GATHERING = { ms: 16_000, rows: 182_400 };
const COUNTING = { ms: 8_000, rows: 9_310 };
let begun: number | null = null;

/** Starts the count again from nothing. */
export function startCounting() {
  begun = Date.now();
}

/** How far the played-out count has got, or null once it is done or never started. */
function counting(): Schema['WrappedProgress'] | null {
  if (begun === null) return null;
  const spent = Date.now() - begun;
  const phase = spent < GATHERING.ms ? GATHERING : COUNTING;
  const into = phase === GATHERING ? spent : spent - GATHERING.ms;
  if (into >= phase.ms) return null;
  return {
    phase: phase === GATHERING ? 'gathering' : 'counting',
    done: Math.round((phase.rows * into) / phase.ms),
    total: phase.rows,
  };
}

/** What /stats answers: partial while the count gathers. */
export function statsNow(): Schema['StatsReport'] {
  const progress = counting();
  return progress?.phase === 'gathering' ? { ...stats, progress } : stats;
}

/** What /wrapped answers: computing while the count runs. */
export function wrappedNow(): Schema['WrappedState'] {
  const progress = counting();
  if (!progress) return wrapped;
  return {
    ...wrapped,
    status: 'computing',
    computed_at: null,
    report: null,
    kaomoji: null,
    progress,
  };
}
