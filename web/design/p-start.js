import { icon } from './kit.js';
import { $, $$, composer, toast } from './components.js';
import {
  composerHTML,
  toolStep,
  traceHead,
  turnFoot,
} from './p-conversation.js';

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
      <p class="lede doc-head" style="padding:0">sixty-eight parts, from a button to a whole turn of conversation, on one set of tokens that any three colours can theme. everything here is live: press it, tab through it, change the colours in the top corner and watch every floor hold.</p>
      <div class="demo-row"><a class="btn" data-variant="primary" href="#/start/parts">${icon('layout-grid')}see every part</a><a class="btn" href="#/flows/a-turn">${icon('message-circle')}watch a turn</a><a class="btn" data-variant="ghost" href="#/foundations/colour">make your own colours</a></div>
    </section>
    <div class="stage" style="padding:28px">
      <section class="panel" data-selected aria-label="a slice of a turn" style="width:min(640px,100%)">
        <header><h2>design system<span class="where">in albedo</span></h2></header>
        <div class="chat" style="padding:4px 24px 16px; display:grid; gap:14px">
          <div class="bubble-row"><div class="bubble">make a design system for albedo, with parts that flow together</div><time>7:06 am</time></div>
          <div class="trace">${traceHead('home-tr', false, 'thought 6s · read web/src/ +9 · edited albedo.css, components.js · ran npm ×4', { added: '6,140', removed: 0 })}<div class="steps" id="home-tr" hidden>${toolStep('home-tr-1', 'files.find', '--edge web/src/lib', '0.1s')}${toolStep('home-tr-2', 'files.edit', 'web/src/lib/chat/Composer.svelte', '0.2s')}${toolStep('home-tr-3', 'run', 'npm --prefix web run check', '8.4s')}</div></div>
          <article class="message"><div class="who">albedo</div><div class="prose"><p>sixty-eight parts on one set of tokens, each with its states, keys and markup.</p></div>
          ${turnFoot({ tools: '31 tools', review: 'review 14 files <span class="plus">+6,140</span><span class="minus">−0</span>' })}</article>
        </div>
        ${composerHTML('home-cmp')}
      </section>
    </div>
    <h2>six rules</h2>
    <div class="principles">${principles.map(([t, f, d]) => `<article class="principle"><span class="face" aria-hidden="true">${f}</span><h3>${t}</h3><p>${d}</p></article>`).join('')}</div>
    <h2>fewer, on purpose</h2>
    <p>the web client grew one part at a time, and it showed in the numbers. the system kept what albedo already did well (tinted surfaces, the face, lowercase words) and settled each value once.</p>
    <div class="table-wrap"><table class="table"><thead><tr><th scope="col">before → now</th><th scope="col">what it counts</th></tr></thead><tbody>${numbers.map(([a, b]) => `<tr><td style="font-weight:600; font-variant-numeric:tabular-nums; white-space:nowrap">${a}</td><td>${b}</td></tr>`).join('')}</tbody></table></div>
    <h2>how it hangs together</h2>
    <div class="rules">
      <div class="rule"><h3>${icon('palette')}theme.js</h3><ul><li>three seeds and a contrast make every colour role</li><li>muted, faint, edge, focus and the speaker colours are solved to WCAG floors</li><li>the same function can run in the settings pane</li></ul></div>
      <div class="rule"><h3>${icon('file-code')}albedo.css</h3><ul><li>tokens, then every part, reading only roles</li><li>variants are data attributes, states are aria attributes</li><li>works alone with the default theme</li></ul></div>
      <div class="rule"><h3>${icon('keyboard')}components.js</h3><ul><li>small behaviours over native elements: dialog, popover, details, range</li><li>roving focus, type-ahead, escape and focus return everywhere</li><li>no framework; each part ports to a svelte component one to one</li></ul></div>
      <div class="rule"><h3>${icon('book-open')}these pages</h3><ul><li>every part with its states, keys, aria and markup</li><li>flows put the parts together the way the app will</li><li>built from the system itself, sidebar and search included</li></ul></div>
    </div>`,
    after(el) {
      composer($('#home-cmp', el), {
        onSend: (text, { setRunning }) => {
          toast({ title: 'sent', desc: text });
          setRunning(true);
          setTimeout(() => setRunning(false), 2500);
        },
      });
    },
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
