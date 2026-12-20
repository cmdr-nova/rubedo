import { live } from './kit.js';
import BarListDemo from './live/BarListDemo.svelte';
import BarListDemoSource from './live/BarListDemo.svelte?raw';
import CalendarHeatmapDemo from './live/CalendarHeatmapDemo.svelte';
import CalendarHeatmapDemoSource from './live/CalendarHeatmapDemo.svelte?raw';
import ConfettiDemo from './live/ConfettiDemo.svelte';
import ConfettiDemoSource from './live/ConfettiDemo.svelte?raw';
import CountUpDemo from './live/CountUpDemo.svelte';
import CountUpDemoSource from './live/CountUpDemo.svelte?raw';
import PunchcardDemo from './live/PunchcardDemo.svelte';
import PunchcardDemoSource from './live/PunchcardDemo.svelte?raw';
import StatTileDemo from './live/StatTileDemo.svelte';
import StatTileDemoSource from './live/StatTileDemo.svelte?raw';
import ShareCardDemo from './live/ShareCardDemo.svelte';
import ShareCardDemoSource from './live/ShareCardDemo.svelte?raw';
import StoryDemo from './live/StoryDemo.svelte';
import StoryDemoSource from './live/StoryDemo.svelte?raw';

// The parts the stats window and the yearly wrapped are built from.
const S = 'stats';

export default [
  {
    group: S,
    id: 'stat-tile',
    title: 'stat tile',
    lede: 'one number and what it counts, lifted on a card. the figure can be short; its title says it exactly.',
    demo: live('demo'),
    do: [
      'lay several in a grid that wraps',
      'put the exact figure in title when the shown one is rounded',
    ],
    dont: [
      'put a chart in one; that is a panel',
      'colour the figure; only a second line carries a tone',
    ],
    a11y: [
      'the figure, the label and the second line read in that order as plain text',
    ],
    tokens: ['--raised', '--rise', '--type-2xl', '--r-lg'],
    live: { demo: StatTileDemo },
    code: [['StatTileDemo.svelte', StatTileDemoSource]],
  },
  {
    group: S,
    id: 'bar-list',
    title: 'bar list',
    lede: 'a ranking: names with their figure, and a bar under each as long as its share of the largest.',
    demo: live('demo'),
    do: [
      'sort it, most first',
      'say a share or a second figure in the note line',
    ],
    dont: [
      'start bars anywhere but zero',
      'use it for a few numbers that do not rank; use stat tiles',
    ],
    a11y: [
      'an ordered list named by <code>label</code>; each row reads its name and figure',
      'the bars are hidden from screen readers, since the figures say it',
    ],
    tokens: ['--accent', '--field', '--mono', '--r-full'],
    live: { demo: BarListDemo },
    code: [['BarListDemo.svelte', BarListDemoSource]],
  },
  {
    group: S,
    id: 'calendar-heatmap',
    title: 'calendar heatmap',
    lede: 'days as squares, a column a week from monday, as deep in the accent as their share of the busiest day.',
    demo: live('demo'),
    do: [
      'say the busiest day in words beside it',
      'start the scroll at the newest weeks',
    ],
    dont: ['use more than four depths; the eye cannot rank more'],
    keys: [
      ['← →', 'a week back or on'],
      ['↑ ↓', 'a day back or on'],
      ['Home End', 'the first or last day'],
    ],
    a11y: [
      'a labelled group with one square in the tab order; each square is a button named by its day in words',
      'pointing changes the line under it; a picked day is said once, politely',
    ],
    tokens: ['--accent', '--field', '--ring'],
    live: { demo: CalendarHeatmapDemo },
    code: [['CalendarHeatmapDemo.svelte', CalendarHeatmapDemoSource]],
  },
  {
    group: S,
    id: 'punchcard',
    title: 'punchcard and hour bars',
    lede: 'when things happen: the week by the hour as dots, or one day by the hour as columns.',
    demo: live('punch') + '<div style="height:24px"></div>' + live('bars'),
    do: ['name the finding in its label: the busiest hour, the chronotype'],
    dont: [
      'ask anyone to read an exact count off it; titles carry those for the curious',
    ],
    a11y: [
      'each is one image to a screen reader, named by its <code>label</code>',
      'every dot and column has a title with its exact count',
    ],
    tokens: ['--accent', '--faint', '--type-2xs'],
    live: { punch: PunchcardDemo, bars: [PunchcardDemo, { bars: true }] },
    code: [['PunchcardDemo.svelte', PunchcardDemoSource]],
  },
  {
    group: S,
    id: 'count-up',
    title: 'count up',
    lede: 'a number that counts up to itself when it appears, easing out over about a second.',
    demo: live('demo'),
    do: ['use it once, for the headline figure of a card'],
    dont: ['count a number that updates while you read it'],
    a11y: [
      'screen readers get the final figure at once; the counting digits are hidden from them',
      'with reduced motion it shows the final figure',
    ],
    tokens: ['--ease-out'],
    live: { demo: CountUpDemo },
    code: [['CountUpDemo.svelte', CountUpDemoSource]],
  },
  {
    group: S,
    id: 'confetti',
    title: 'confetti',
    lede: 'little glyphs in the theme’s colours falling over a box for a few seconds. for an ending worth it.',
    demo: live('demo'),
    do: ['save it for the end of something, once'],
    dont: ['use it to confirm an ordinary action'],
    a11y: [
      'decoration: hidden from screen readers',
      'nothing falls with reduced motion',
    ],
    tokens: [
      '--accent',
      '--you',
      '--subagent',
      '--peer',
      '--warning',
      '--success',
    ],
    live: { demo: ConfettiDemo },
    code: [['ConfettiDemo.svelte', ConfettiDemoSource]],
  },
  {
    group: S,
    id: 'story',
    title: 'story and story card',
    lede: 'cards one at a time with a bar each along the top that fills while the card stays. the yearly wrapped is one.',
    demo: live('demo'),
    do: [
      'write each card around one figure, with a kicker, a sentence or two and a kaomoji',
      'let the last card stay, with a way on',
    ],
    dont: ['put more than one decision on a card', 'hide the pause'],
    keys: [
      ['→', 'the next card'],
      ['←', 'the card before'],
      ['Space', 'pauses or plays, unless a button has the focus'],
    ],
    a11y: [
      'a region named by <code>label</code> whose buttons are the tab stops; the arrows and space work from any of them, and from a card after a press on it',
      'each card is a group named “n of count” whose words are read politely as it comes',
      'a visible pause button, so nothing moves on that you cannot stop',
      'a press on the left third goes back and anywhere else goes on, except on a control inside the card',
      'with reduced motion cards fade in without moving',
    ],
    tokens: ['--type-display', '--surface', '--accent', '--face'],
    live: { demo: StoryDemo },
    code: [['StoryDemo.svelte', StoryDemoSource]],
  },
  {
    group: S,
    id: 'share-card',
    title: 'share card',
    lede: 'a picture to post, 1200 by 675: a few figures in the page’s own colours, drawn in the browser, saved as a png or copied.',
    demo: live('demo'),
    do: [
      'put four figures on it at most, and the one thing worth bragging about big',
      'copy words beside the picture, so a paste into a text field still says it',
    ],
    dont: [
      'load a font or picture from the network for it; it must work offline',
    ],
    keys: [['Tab', 'reaches save and copy']],
    a11y: [
      'the preview is an image named by <code>label</code>, which says every figure on it',
      'save and copy say what happened once, politely',
      'copy shows only where the browser has a clipboard; it falls back to the words when pictures cannot go on it',
    ],
    tokens: ['--surface', '--raised', '--accent', '--accent-soft', '--you'],
    live: { demo: ShareCardDemo },
    code: [['ShareCardDemo.svelte', ShareCardDemoSource]],
  },
];
