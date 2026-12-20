import { icon, live } from './kit.js';
import ChatScene from './live/ChatScene.svelte';

const principles = [
  [
    'light given back',
    '(・ω・)',
    'depth is how much light a surface gives back: raised things are lighter and rest on a soft shadow, fields and wells are darker and sit below. never a border drawn round a shadow.',
  ],
  [
    'any three colours, always readable',
    '(・∀・)',
    'a ground, an ink and an accent make every token. text, edges and the focus ring are solved to their contrast floors, so no theme can make albedo hard to read.',
  ],
  [
    'one of each',
    '(・_・)',
    'one button shape, one field, one row, one ring, one radius scale. two things that look alike behave alike; two that behave alike look alike.',
  ],
  [
    'states live in aria',
    '(＾▽＾)',
    'selected, pressed, expanded, invalid and busy are drawn from aria attributes, so a part cannot look selected without saying so to a screen reader.',
  ],
  [
    'keys first, fingers welcome',
    '(・ω・)ノ',
    'everything is reachable and named from the keyboard. targets are 24px for a pointer and grow to 40 or more on a touch screen.',
  ],
  [
    'motion explains',
    '(・ω・)~',
    'things open from what opened them, in 160ms, and leave faster than they came. what you summon from the keyboard appears at once. reduced motion keeps the fades.',
  ],
];
const numbers = [
  ['23 → 6', "corner radii in the web client's styles"],
  ['17 → 4', 'heights between 18 and 48px, where controls live'],
  ['14 → 3', 'transition durations'],
  ['2.3:1 → 7:1', 'focus ring contrast against a window, default light theme'],
  ['2.9:1 → 4.5:1', 'the faintest text on a field, now held to the text floor'],
];

export default [
  {
    group: 'start',
    id: 'home',
    title: 'albedo design system',
    lede: '',
    render: () => `
    <section class="hero">
      <span class="face" style="font-size:22px">(・ω・)ノ</span>
      <h1>the parts albedo is built from.</h1>
      <p class="lede doc-head" style="padding:0">the parts the web client is built from, from a button to a whole turn of conversation, on one set of tokens that any three colours can theme. the examples are the client's own components: press them, tab through them, change the colours in the top corner and watch every floor hold.</p>
      <div class="demo-row"><a class="btn" data-variant="primary" href="#/start/parts">${icon('layout-grid')}see every part</a><a class="btn" href="#/flows/a-turn">${icon('message-circle')}watch a turn</a><a class="btn" data-variant="ghost" href="#/foundations/colour">make your own colours</a></div>
    </section>
    <div class="stage" style="padding:28px">${live('chat')}</div>
    <h2>six rules</h2>
    <div class="principles">${principles.map(([t, f, d]) => `<article class="principle"><span class="face" aria-hidden="true">${f}</span><h3>${t}</h3><p>${d}</p></article>`).join('')}</div>
    <h2>fewer, on purpose</h2>
    <p>the web client grew one part at a time, and it showed in the numbers. the system kept what albedo already did well (tinted surfaces, the face, lowercase words) and settled each value once.</p>
    <div class="table-wrap"><table class="table"><thead><tr><th scope="col">before → now</th><th scope="col">what it counts</th></tr></thead><tbody>${numbers.map(([a, b]) => `<tr><td style="font-weight:600; font-variant-numeric:tabular-nums; white-space:nowrap">${a}</td><td>${b}</td></tr>`).join('')}</tbody></table></div>
    <h2>how it hangs together</h2>
    <div class="rules">
      <div class="rule"><h3>${icon('palette')}theme.ts</h3><ul><li>three seeds and a contrast make every colour role</li><li>muted, faint, edge, focus and the speaker colours are solved to WCAG floors</li><li>prefs.svelte.ts paints the roles on the page as the palette changes</li></ul></div>
      <div class="rule"><h3>${icon('file-code')}app.css</h3><ul><li>the roles' defaults, then every scale: space, corners, heights, motion, type</li><li>parts read roles, never seeds or fixed colours</li><li>variants are props, states are aria attributes</li></ul></div>
      <div class="rule"><h3>${icon('keyboard')}ui/parts</h3><ul><li>the svelte parts every screen is built from</li><li>roving focus, escape and focus return built in</li><li>a new part gets its page here in the same change</li></ul></div>
      <div class="rule"><h3>${icon('book-open')}these pages</h3><ul><li>every example is the client's own component, fed fixture data</li><li>changing a part changes its page; <code>npm run check</code> checks both</li><li>patterns with no part yet stay drawn in the guide's own markup</li></ul></div>
    </div>`,
    live: { chat: [ChatScene, { session: 'design', height: 560 }] },
  },
  {
    group: 'start',
    id: 'parts',
    title: 'every part',
    lede: 'all of it on one page',
    render: () => '',
    after: null,
  },
];
