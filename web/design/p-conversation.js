import { icon as i, esc } from './kit.js';
import { $, $$, toast, composer, enhance } from './components.js';

const V = 'conversation';
const chev = i('chevron-right').replace('<i ', '<i class="chev" ');
const face = (frames = ['(・ω・)', '(・ω・)ノ', '(・ω・)~', '(・ω・)ゞ']) =>
  `<span class="face-live face" role="img" aria-label="working">${frames.map((f, n) => `<span ${n ? '' : 'data-on'}>${f}</span>`).join('')}</span>`;
export const codeDiff = `<div class="code-block" data-numbers>
  <header>${i('file-code')}<span class="file">web/src/app.css</span><span class="plus">+3</span><span class="minus">−2</span>
    <button class="btn" data-variant="ghost" data-size="sm" data-icon data-wrap-toggle aria-pressed="false" aria-label="wrap lines" data-tip="wrap lines">${i('wrap-text')}</button>
    <button class="btn" data-variant="ghost" data-size="sm" data-icon data-copy aria-label="copy" data-tip="copy">${i('copy')}</button><span class="sr-only sr-live" aria-live="polite"></span></header>
  <pre><code><span class="ln"><span class="mk"> </span><span class="tok-c">/* one ring for everything that takes focus */</span></span><span class="ln" data-diff="-"><span class="mk">−</span><span class="tok-k">--focus-ring</span>: color-mix(in oklab, <span class="tok-f">var</span>(--seed-accent) <del><span class="tok-n">45%</span></del>, transparent);</span><span class="ln" data-diff="+"><span class="mk">+</span><span class="tok-k">--ring</span>: <span class="tok-n">2px</span> solid <span class="tok-f">var</span>(<ins>--focus</ins>);</span><span class="ln" data-diff="+"><span class="mk">+</span><span class="tok-k">--ring-offset</span>: <span class="tok-n">2px</span>;</span><span class="ln"><span class="mk"> </span></span><span class="ln" data-diff="-"><span class="mk">−</span>button:focus-visible { <span class="tok-k">outline</span>: <span class="tok-n">2px</span> solid <span class="tok-f">var</span>(--focus-ring); }</span><span class="ln" data-diff="+"><span class="mk">+</span>:focus-visible { <span class="tok-k">outline</span>: <span class="tok-f">var</span>(--ring); <span class="tok-k">outline-offset</span>: <span class="tok-f">var</span>(--ring-offset); }</span></code></pre>
</div>`;
// one tool call in a trace: a status, the tool's name and its argument, how long it took
export const toolStep = (
  id,
  name,
  arg,
  took,
  { status = 'done', open = false, detail = '' } = {},
) => {
  const mark =
    status === 'running'
      ? '<span class="spinner" data-size="sm" role="status" aria-label="running"></span>'
      : i(status === 'failed' ? 'x' : 'check');
  const word =
    status === 'done' ? '' : `<span class="sr-only">${status}</span>`;
  return `<div class="step" data-status="${status}"><button class="line" data-disclosure aria-expanded="${open}" aria-controls="${id}"><span class="status">${mark}</span><span class="name">${name}</span>${word}<span class="summary">${esc(arg)}</span>${took ? `<span class="took">${took}</span>` : ''}</button><div class="detail" id="${id}" ${open ? '' : 'hidden'}>${detail}</div></div>`;
};
export const thoughtStep = (id, text, took) =>
  `<div class="step" data-kind="thought"><button class="line" data-disclosure aria-expanded="false" aria-controls="${id}"><span class="status">${i('brain')}</span><span class="summary">${text.split('. ')[0]}</span>${took ? `<span class="took">${took}</span>` : ''}</button><div class="detail" id="${id}" hidden><p style="margin:0">${text}</p></div></div>`;
// the folded line says what the stretch did; the counts open its review
export const traceHead = (id, open, text, { added, removed, failed } = {}) =>
  `<div class="head"><button class="line" data-disclosure aria-expanded="${open}" aria-controls="${id}">${chev}<span class="text">${text}</span>${failed ? `<span class="failed">${failed} failed</span>` : ''}</button>${added || removed ? `<button class="counts" aria-label="review these changes"><span class="plus">+${added}</span> <span class="minus">−${removed}</span></button>` : ''}</div>`;
const out = (lines, tone = '') =>
  `<div class="code-block" ${tone ? `data-tone="${tone}"` : ''}><pre><code>${lines.map((l) => `<span class="ln out">${esc(l)}</span>`).join('')}</code></pre></div>`;
export const traceHTML = (id, open = true) => `<div class="trace">
  ${traceHead(id, open, 'thought 4s · searched --focus-ring · edited app.css · ran npm ×2', { added: 3, removed: 2, failed: 1 })}
  <div class="steps" id="${id}" ${open ? '' : 'hidden'}>
    ${thoughtStep(`${id}-t`, 'the focus ring is 45% alpha; on the default light theme that is about 2.3:1, under the 3:1 a focus indicator needs. a solid accent ring is 7:1. the outline already sits outside, so offset 2 keeps it off the edge.', '4s')}
    ${toolStep(`${id}-1`, 'files.find', '--focus-ring web/src', '0.1s', { detail: out(['web/src/app.css:84:  --focus-ring: color-mix(…)', 'web/src/app.css:258:   outline: 2px solid var(--focus-ring);']) })}
    ${toolStep(`${id}-2`, 'files.edit', 'web/src/app.css', '0.2s', { open: true, detail: codeDiff })}
    ${toolStep(`${id}-3`, 'run', 'npm --prefix web run check', '8.4s', { status: 'failed', detail: out(['Menu.svelte:212  unknown custom property --focus-ring', '1 error'], 'danger') })}
    <div class="step" data-kind="note">one stale use in Menu.svelte; fixing it too.</div>
    ${toolStep(`${id}-4`, 'run', 'npm --prefix web run check', '', { status: 'running' })}
  </div>
</div>`;
// the turn's foot: albedo's face, how many tools, the review of what changed, when
export const turnFoot = ({
  face = '(・ω・)ノ',
  tools = '',
  review = '',
  time = '7:12 am',
} = {}) =>
  `<footer class="turn-foot"><span class="face" aria-hidden="true">${face}</span>${tools ? `<span class="meta">${tools}</span>` : ''}${review ? `<button class="chip-link">${i('git-compare')}${review}</button>` : ''}<time>${!review && tools ? '· ' : ''}${time}</time>
    <span class="actions"><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="trace this turn" data-tip="trace this turn">${i('activity')}</button><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="copy" data-tip="copy">${i('copy')}</button></span></footer>`;
const msg = `<article class="message" aria-label="albedo, 7:12 am">
  <div class="who">albedo</div>
  <div class="prose"><p>the ring was 45% alpha, about 2.3:1 on the default light theme. it is a solid accent now, 7:1, and one rule draws it for every part.</p></div>
  ${turnFoot({ tools: '4 tools', review: 'review 2 files <span class="plus">+4</span><span class="minus">−3</span>' })}
</article>`;
// albedo's questions, docked above the composer: one tab per question, keys to pick, send or skip
export const questionnaire = (
  id,
  {
    title = 'surface for the design system',
    tabs = ['surface', 'edges'],
    q = 'which surface should the system use?',
    options = [
      ['lit', 'raised parts catch light, fields sink', true],
      ['tint', 'what albedo does today, tidied'],
      ['hairline', 'a thin edge round everything'],
    ],
  } = {},
) => `<form class="questionnaire" aria-labelledby="${id}-q">
  <header>${i('message-circle-question')}<span class="title">${title}</span><span class="badge" data-tone="accent">waiting</span><button class="btn" data-variant="ghost" data-size="sm" data-icon type="button" aria-label="collapse questions" data-tip="collapse">${i('chevron-down')}</button></header>
  ${tabs.length > 1 ? `<div class="q-tabs" role="tablist" aria-label="questions">${tabs.map((t, n) => `<button type="button" role="tab" aria-selected="${!n}"><span class="state-dot"></span>${t}</button>`).join('')}</div>` : ''}
  <fieldset class="fieldset"><legend class="q" id="${id}-q">${q}</legend><div class="options">
    ${options.map(([t, d, rec], n) => `<label class="choice"><input type="radio" class="radio" name="${id}" value="${t}"><span><span class="top"><span class="title">${t}</span>${rec ? '<span class="badge" data-tone="accent">recommended</span>' : ''}</span><span class="desc">${d}</span></span><kbd class="key">${n + 1}</kbd></label>`).join('\n    ')}
    <label class="choice" data-custom><input type="radio" class="radio" name="${id}" value="other" aria-label="something else"><input type="text" class="input" placeholder="something else…" aria-label="something else"></label>
  </div></fieldset>
  <footer><button class="btn" data-variant="ghost" type="button" data-dismiss>dismiss</button><span class="spacer"></span><button class="btn" type="button" data-skip>skip${i('arrow-right')}</button><button class="btn" data-variant="primary" type="submit">send<kbd>⌘↵</kbd></button></footer>
</form>`;
export const att = (
  name,
  meta,
  kind = 'file',
  state = '',
  ic = 'file-text',
  removable = true,
) => `<div class="attachment" ${kind === 'image' ? 'data-kind="image"' : ''} ${state ? `data-state="${state}"` : ''} role="listitem">
  <span class="thumb" ${kind === 'image' ? `style="background-image:url(img/${name}.jpg)"` : ''}>${kind === 'image' ? '' : i(ic)}</span>
  <span class="body"><span class="name">${kind === 'image' ? name.replace(/-/g, ' ') : name}</span><span class="meta">${meta}</span></span>
  ${removable ? `<button class="btn" data-variant="ghost" data-icon data-remove aria-label="remove ${name}">${i('x')}</button>` : ''}</div>`;
export const composerHTML = (
  id,
  { attachments = true } = {},
) => `<div class="composer dropzone" data-label="drop to attach" id="${id}">
  ${attachments ? `<div class="attachments" role="list" aria-label="attached">${att('real-tiles', '1440 × 900', 'image')}${att('tokens.css', '7.6 kb · css', 'file', '', 'file-code')}</div>` : ''}
  <textarea rows="1" placeholder="message albedo…" aria-label="message"></textarea>
  <div class="tools">
    <button class="context-chip" aria-label="context 62% full" data-tip="context: 62% of 200k"><span class="context-ring" style="--v:62" aria-hidden="true"></span>62%</button>
    <span class="model-picker"><button class="model-chip" data-popover aria-controls="${id}-model" aria-label="model: opus 5"><span class="brand" style="--mark:url(img/claude.svg)" aria-hidden="true"></span>opus 5</button><span class="link" aria-hidden="true">·</span><button class="model-chip word" data-popover aria-controls="${id}-model" aria-label="reasoning: high">high</button></span>
    <span class="spacer"></span>
    <button class="tool" aria-label="attach files" data-tip="attach files">${i('paperclip')}</button>
    <button class="tool" aria-label="pop out into a note" data-tip="pop out into a note">${i('external-link')}</button>
    <button class="send" aria-label="send" data-tip="send" data-tip-key="↵">${i('arrow-up')}</button>
  </div>
</div>
<div class="pane" id="${id}-model" aria-label="model and effort" data-pad style="width:260px"><div style="display:grid; gap:12px"><span class="label" id="${id}-ml">reasoning</span><div class="segmented" role="radiogroup" aria-labelledby="${id}-ml" data-toggle-group><button role="radio" aria-checked="false">low</button><button role="radio" aria-checked="true">high</button><button role="radio" aria-checked="false">max</button></div></div></div>`;

export default [
  {
    group: V,
    id: 'message',
    isNew: true,
    title: 'message',
    lede: "albedo's turn. no box around it: the words are the surface, and the turn ends on albedo's face, the changes it made and the time.",
    demo: `<div class="on-surface chat" style="width:min(640px,100%)">${msg}</div>`,
    do: [
      'name the sender once for a run of messages',
      'end every turn on its foot: the face, what changed, when',
    ],
    dont: [
      "box albedo's words in a bubble; bubbles are for people",
      'hide the actions from keyboard or touch',
    ],
    keys: [
      ['Tab', "reaches the foot's actions, which show while it has focus"],
    ],
    a11y: [
      'an <code>article</code> named by sender and time',
      'the face is decorative here; the trace and changes are buttons with words',
    ],
    tokens: ['--agent', '--type-xl', '--canvas-scale', '--field'],
  },
  {
    group: V,
    id: 'bubble',
    isNew: true,
    title: 'bubble',
    lede: 'what a person said, on their side. it tells you when it is queued, sending, or did not go.',
    demo: `
<div class="on-surface chat" style="width:min(640px,100%); display:grid; gap:16px">
  <div class="bubble-row"><div class="bubble">make a design system for albedo, with components that flow together</div><time>7:06 am</time></div>
  <div class="bubble-row"><div class="bubble"><div class="attachments" role="list" aria-label="attached">${att('real-tiles', '1440 × 900', 'image', '', '', false)}</div>this is the board today</div><time>7:07 am</time></div>
  <div class="bubble-row" data-state="queued"><div class="bubble">and keep it lowercase</div><span class="state">${i('clock')}queued after this turn <button class="btn" data-variant="ghost" data-size="sm">edit</button></span></div>
  <div class="bubble-row" data-state="failed"><div class="bubble">ship it</div><span class="state">${i('circle-alert')}not sent: valefar is offline <button class="btn" data-size="sm">retry</button></span></div>
  <div class="bubble-row" data-from="subagent"><div class="who" data-from="subagent">scout <span class="via">mail</span></div><div class="bubble">read all ten skills; notes are in /tmp/skills.md</div></div>
</div>`,
    do: ['keep the state beside the bubble in words'],
    dont: ['colour a failure without saying what failed and what to do'],
    a11y: [
      'state lines are text, not icons alone',
      'mail from a subagent or peer says who and how it came',
    ],
    tokens: ['--field', '--accent', '--subagent', '--edge', '--danger'],
  },
  {
    group: V,
    id: 'message-scroller',
    isNew: true,
    title: 'message scroller',
    lede: 'follows the end while albedo writes. scroll up to read, and new words wait behind a button instead of pulling you away.',
    demo: `
<div class="panel" style="width:min(560px,100%); height:340px; display:flex; flex-direction:column">
  <header><h2>design system <span class="where">in albedo</span></h2><button class="btn" data-size="sm" id="stream">${i('play')}write more</button></header>
  <div class="scroller chat"><div class="log" role="log" aria-label="conversation" tabindex="0" id="ms-log">
    <div class="bubble-row"><div class="bubble">walk me through the tokens</div></div>
    <article class="message"><div class="who">albedo</div><div class="prose"><p>three seeds make every colour. the ground, the ink and the accent go in; twenty-nine roles come out.</p></div></article>
  </div><button class="latest" aria-label="jump to the newest reply">${i('arrow-down')}<span class="n">new reply</span><span class="unread"></span></button></div>
</div>`,
    after(el) {
      const log = $('#ms-log', el);
      const words = [
        'muted is solved to 4.5:1 on every surface, including the field.',
        'faint is for icons and disabled things, held to 3:1.',
        'the edge is what makes a field findable; it is 3:1 too.',
        'the focus ring is the accent, walked until it meets 3:1.',
        'and the speaker colours are a hue turn from the accent, each checked for 4.5:1.',
      ];
      let n = 0;
      $('#stream', el).addEventListener('click', () => {
        const a = document.createElement('article');
        a.className = 'message';
        a.innerHTML = '<div class="prose"><p></p></div>';
        log.append(a);
        const p = $('p', a);
        const w = words[n++ % words.length].split(' ');
        let k = 0;
        const t = setInterval(() => {
          p.textContent += (k ? ' ' : '') + w[k++];
          if (k >= w.length) clearInterval(t);
        }, 90);
      });
    },
    do: [
      'keep your place when you scroll up',
      'say how much is new on the way back',
    ],
    dont: ['announce every streamed word to a screen reader'],
    keys: [
      ['↑ ↓ Page Up Page Down', 'scroll the focused log'],
      ['Enter', 'on the button, jump to the end'],
    ],
    a11y: [
      'a <code>role="log"</code> region; a turn is announced when it ends, not word by word',
      'the jump button is a real button with its own name',
    ],
    tokens: ['--raised', '--float', '--r-full'],
  },
  {
    group: V,
    id: 'trace',
    isNew: true,
    title: 'trace',
    lede: 'the work behind a turn, folded to one line: how long, and what was done. open it for each thought and tool, and open a tool for what went in and came out.',
    demo: `<div class="on-surface chat" style="width:min(680px,100%)">${traceHTML('tr1')}</div>`,
    do: [
      'summarise in counts and time on the folded line',
      'mark failures in words and colour; keep going lines spinning',
    ],
    dont: ['open every step by default', 'animate a step that is done'],
    keys: [
      ['Enter or Space', 'opens or folds the trace or a step'],
      ['Tab', 'through the steps'],
    ],
    a11y: [
      'each line is a disclosure button with <code>aria-expanded</code>',
      'status is an icon and a word in the name: done, failed, running',
    ],
    tokens: ['--line', '--muted', '--success', '--danger', '--mono'],
  },
  {
    group: V,
    id: 'code-block',
    isNew: true,
    title: 'code block',
    lede: 'a file, a change, or what a command printed. sunk into the surface, with copy and wrap where you look.',
    demo: `<div style="display:grid; gap:14px; width:min(680px,100%)">${codeDiff}
<div class="code-block"><header>${i('terminal')}<span class="file">valefar</span><button class="btn" data-variant="ghost" data-size="sm" data-icon data-copy aria-label="copy" data-tip="copy">${i('copy')}</button><span class="sr-only sr-live" aria-live="polite"></span></header><pre><code><span class="ln"><span class="prompt-sign">$ </span>nix develop -c ./test.sh</span><span class="ln out">ok   apps/albedo      412 tests   3m 10s</span><span class="ln out">ok   web              188 tests     41s</span><span class="ln" style="color:var(--success)">GATE: PASS</span></code></pre></div></div>`,
    do: [
      'show additions and removals with a sign as well as a colour',
      'let long output fold with a count',
    ],
    dont: ['make people select text to copy it'],
    keys: [
      ['Tab', 'to copy and wrap'],
      ['Enter', 'copies; the button says copied'],
    ],
    a11y: [
      'line numbers and +/− marks are not copied or read',
      'copied is announced politely',
    ],
    tokens: ['--well', '--sunk', '--success', '--danger', '--mono'],
  },
  {
    group: V,
    id: 'questionnaire',
    isNew: true,
    title: 'questionnaire',
    lede: 'albedo asking you to choose. one tap or one key answers it; skip is always there; your answer stays in the chat.',
    demo: `<div data-q-holder style="width:min(560px,100%)">${questionnaire('qn1')}</div>`,
    after(el) {
      $('[data-skip]', el).addEventListener('click', () =>
        toast({
          title: 'skipped',
          desc: 'albedo will decide and say what it chose',
          icon: 'skip-forward',
        }),
      );
    },
    do: [
      'mark a recommendation and say why in its line',
      'offer “something else” with a text box',
    ],
    dont: ['ask more than four things at once'],
    keys: [
      ['1–4', 'pick an option'],
      ['↑ ↓', 'move between options'],
      ['Enter', 'answer'],
    ],
    a11y: [
      'a form with a <code>fieldset</code> and <code>legend</code>; options are real radios',
      'the answer replaces it as a status line you can change',
    ],
    tokens: ['--field', '--accent', '--raised', '--r-xl'],
  },
  {
    group: V,
    id: 'attachment',
    isNew: true,
    title: 'attachment',
    lede: 'a file or picture going along with a message, and how its upload is going.',
    demo: `
<div class="attachments" role="list" aria-label="attachments" style="width:min(600px,100%)">
  ${att('real-tiles', '1440 × 900', 'image')}${att('sketch-lit-dark', '1280 × 760', 'image')}
  ${att('tokens.css', '7.6 kb · css', 'file', '', 'file-code')}
  <div class="attachment" data-state="uploading" role="listitem" style="--v:62%"><span class="thumb">${i('file-archive')}</span><span class="body"><span class="name">captures.zip</span><span class="meta">uploading · 62%</span></span><button class="btn" data-variant="ghost" data-icon aria-label="cancel the upload">${i('x')}</button></div>
  <div class="attachment" data-state="failed" role="listitem"><span class="thumb">${i('file-video')}</span><span class="body"><span class="name">recording.mov</span><span class="meta">too big: 64 mb at most</span></span><button class="btn" data-variant="ghost" data-icon aria-label="remove recording.mov">${i('x')}</button></div>
</div>`,
    after(el) {
      el.querySelector('.stage').addEventListener('click', (e) => {
        const x = e.target.closest('[data-remove]');
        if (x) {
          x.closest('.attachment').remove();
          toast({ title: 'removed', icon: 'paperclip', duration: 2000 });
        }
      });
    },
    do: ['say why one failed and what the limit is'],
    dont: ['drop a failed file silently'],
    a11y: [
      'a list; each remove button names its file',
      'progress is in words as well as the ring',
    ],
    tokens: ['--raised', '--rise', '--danger'],
  },
  {
    group: V,
    id: 'marker',
    isNew: true,
    title: 'marker',
    lede: 'ties a passage to a note or a source. point at the pin and both light up; the note follows the words wherever the window goes.',
    demo: `
<div style="display:grid; grid-template-columns:minmax(0,1fr) 220px; gap:20px; width:100%">
  <div class="prose" style="font-size:15px">the tiled board <mark class="marker">keeps every window mounted</mark><button class="pin" data-note="note1" aria-label="note 1">1</button>, and a move only changes where it shows. notes <mark class="marker">tie to a passage and follow it</mark><button class="pin" data-note="note2" aria-label="note 2">2</button>, and a source<button class="pin" data-kind="source" data-note="note3" aria-label="source 3">3</button> can be cited the same way.</div>
  <div class="notes" aria-label="notes">
    <div class="note-card" id="note1" tabindex="-1"><span class="pin" aria-hidden="true">1</span><b>check memory</b><span class="quote">keeps every window mounted</span></div>
    <div class="note-card" id="note2" tabindex="-1"><span class="pin" aria-hidden="true">2</span><b>dawn asked about this</b><span class="quote">tie to a passage</span></div>
    <div class="note-card" id="note3" tabindex="-1"><span class="pin" data-kind="source" aria-hidden="true">3</span><b>robot-docs/web.md</b><span class="quote">scrolling tiles</span></div>
  </div>
</div>`,
    do: ['keep the highlight faint until someone looks at it'],
    dont: ['highlight in a colour that means something else'],
    keys: [
      ['Tab', 'to a pin; its passage lights'],
      ['Enter', 'goes to its note'],
    ],
    a11y: [
      'each pin is a button described by its note',
      'the passage is a <code>mark</code>, so it is read as highlighted',
    ],
    tokens: ['--accent', '--on-accent', '--raised'],
  },
  {
    group: V,
    id: 'composer',
    isNew: true,
    title: 'composer',
    lede: 'where you write to albedo: words, attachments, the model and how hard it thinks, and how full the context is. send becomes stop while albedo works.',
    demo: `<div class="on-surface" style="width:min(640px,100%); padding:12px 0 0">${composerHTML('cmp1')}</div>`,
    after(el) {
      const c = composer($('#cmp1', el), {
        onSend: (text, { setRunning }) => {
          toast({ title: 'sent', desc: text });
          setRunning(true);
          setTimeout(() => setRunning(false), 3000);
        },
      });
    },
    do: ['keep the model and context in sight while writing'],
    dont: ['send on Enter while an IME is composing'],
    keys: [
      ['Enter', 'sends'],
      ['⇧ Enter', 'a new line'],
      ['Esc', 'while albedo works, stops it (in the app)'],
    ],
    a11y: [
      'the field is named; send and stop swap their names, not just their icons',
      'the context ring has a name and a tooltip with the numbers',
    ],
    tokens: ['--raised', '--edge', '--focus', '--r-xl'],
  },
  {
    group: V,
    id: 'face',
    isNew: true,
    title: 'face',
    lede: "albedo's presence: a kaomoji that idles, steps through frames while it works, sleeps, frets when something broke, and waves when it waits on you.",
    demo: `
<div class="states" style="width:100%">
  <div><span class="demo-label">idle</span><span class="face" style="font-size:18px">(・ω・)</span></div>
  <div><span class="demo-label">working</span><span style="font-size:18px">${face()}</span></div>
  <div><span class="demo-label">waiting on you</span><span class="face" style="font-size:18px">(・ω・)ノ</span></div>
  <div><span class="demo-label">asleep</span><span class="face" data-state="asleep" style="font-size:18px">(－ω－) zz</span></div>
  <div><span class="demo-label">something broke</span><span class="face" data-state="error" style="font-size:18px">(；ω；)</span></div>
</div>`,
    do: [
      "keep it albedo's alone, in the agent colour",
      'step all faces on one clock',
    ],
    dont: ['use it as an icon or emoji for anything else'],
    a11y: [
      'a moving face has <code>role="img"</code> and a name: “working”',
      'reduced motion holds the first frame',
    ],
    tokens: ['--face', '--agent'],
  },
];
