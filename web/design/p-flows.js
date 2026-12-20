import { icon as i } from './kit.js';
import { $, $$, toast, composer, enhance, calendar } from './components.js';
import {
  composerHTML,
  questionnaire,
  toolStep,
  thoughtStep,
  traceHead,
  turnFoot,
} from './p-conversation.js';

const F = 'flows';
const liveFace = `<span class="face-live face" role="img" aria-label="working"><span data-on>(・ω・)</span><span>(・ω・)ノ</span><span>(・ω・)~</span><span>(・ω・)ゞ</span></span>`;
// the session rail as the client draws it: filter and new on top, then sessions by day
const railRow = ({ name, where, when, pinned, open, current, id }) =>
  `<div class="row" ${open ? 'data-open' : ''} ${current ? 'data-current' : ''}><a class="main" href="#" data-nav ${current ? 'aria-current="page"' : ''}><span class="name">${pinned ? '<span class="star" aria-label="pinned">★</span>' : ''}${name}</span><span class="when" ${id ? `id="${id}"` : ''}>${when}</span><span class="where">${where}</span></a><span class="actions"><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="open full screen" data-tip="open full screen">${i('maximize-corners')}</button><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="${pinned ? 'unpin' : 'pin'}" data-tip="${pinned ? 'unpin' : 'pin'}">${i('pin')}</button><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="archive" data-tip="archive">${i('archive')}</button></span></div>`;
export const sessionRail = (current = 'design system', attrs = '') => {
  const today = [
    {
      name: current,
      where: 'albedo',
      when: '2m',
      open: true,
      current: true,
      id: 'row-face',
    },
    { name: 'mcp editor parity', where: 'albedo', when: '2h', open: true },
    { name: 'ghostty light mode', where: 'dotfiles', when: '5h' },
    { name: 'valefar rebuild', where: 'valefar:~/ark', when: '6h' },
  ];
  return `<aside class="session-rail" aria-label="sessions" ${attrs}>
  <div class="top"><label class="input-group">${i('search')}<input placeholder="filter sessions" aria-label="filter sessions"><kbd>/</kbd><button class="btn" data-variant="ghost" data-size="sm" data-icon type="button" aria-label="filter options" data-tip="filter sessions">${i('filter')}</button></label><button class="btn" aria-label="new session" data-tip="new session">${i('plus')}<kbd>S</kbd></button></div>
  <div class="chips" aria-label="session filters"><button class="btn chip" data-size="sm"><span class="token">-is:children</span></button><button class="btn chip" data-size="sm"><span class="token">-is:empty</span></button></div>
  <nav aria-label="sessions">
    <h3>pinned<span class="count">1</span></h3><div class="rows">${railRow({ name: 'bonsai cache tuning', where: 'valefar:~/bonsai', when: '1h', pinned: true })}</div>
    <h3>today<span class="count">${today.length}</span></h3><div class="rows">${today.map(railRow).join('')}</div>
  </nav>
</aside>`;
};
const answer =
  'the composer had no edge in dark mode, so on a dark field it vanished. it now uses the edge token like every field, 3:1 against the window, and the check passes.';
// what the live turn does, one step at a time: [kind, name, argument, ms, its clause in the trace's line]
const steps = [
  [
    'thought',
    '',
    "the dark theme's field is close to the surface; checking the edge there",
    1200,
    'thought 1s',
  ],
  ['tool', 'files.find', '--edge web/src/lib', 900, 'searched --edge'],
  [
    'tool',
    'files.edit',
    'web/src/lib/chat/Composer.svelte',
    1100,
    'edited Composer.svelte',
  ],
  ['tool', 'run', 'npm --prefix web run check', 1600, 'ran npm'],
];

function turnPage() {
  return `<header class="doc-head"><h1>a turn</h1><p class="lede">a whole turn, made of the parts: the rail, a window, bubbles, a trace that grows as albedo works, a code change, a question, the composer.</p>
    <div class="demo-row"><button class="btn" data-variant="primary" id="play-turn">${i('play')}play a turn</button></div></header>
  <div class="flow-frame">${sessionRail()}
    <div class="board"><section class="panel" data-selected aria-label="design system">
      <header><button class="btn phone-only" data-variant="ghost" data-size="sm" data-icon aria-label="back to sessions">${i('chevron-left')}</button><h2>design system<span class="where wide-only">in albedo</span></h2><span id="win-face"></span><button class="btn wide-only" data-variant="ghost" data-size="sm" data-icon aria-label="open a terminal in albedo" data-tip="open a terminal">${i('terminal')}</button><button class="btn" data-variant="ghost" data-size="sm" data-icon data-menu aria-controls="win-menu" aria-label="window menu" data-tip="window menu">${i('ellipsis')}</button><button class="btn wide-only" data-variant="ghost" data-size="sm" data-icon aria-label="focus window" data-tip="focus window">${i('maximize-corners')}</button><button class="btn wide-only" data-variant="ghost" data-size="sm" data-icon aria-label="close window" data-tip="close window">${i('x')}</button></header>
      <div class="pane" role="menu" id="win-menu" aria-label="session"><div class="item" role="menuitem">${i('pencil')}<span class="body"><span class="title">rename</span></span></div><div class="item" role="menuitem">${i('git-fork')}<span class="body"><span class="title">fork</span></span></div><hr><div class="item" role="menuitem" data-tone="danger">${i('archive')}<span class="body"><span class="title">archive</span></span></div></div>
      <div class="scroller chat"><div class="log" role="log" aria-label="conversation" tabindex="0" id="turn-log">
        <div class="bubble-row"><div class="bubble">the composer disappears in dark mode, can you look?</div><time>7:10 am</time></div>
        <div class="trace">${traceHead('ft1', false, 'thought 2s · read Composer.svelte, app.css')}<div class="steps" id="ft1" hidden>${thoughtStep('ft1-t', 'the field and the window are close in the dark theme, so a fill alone cannot mark the edge.', '2s')}${toolStep('ft1-1', 'files.read', 'web/src/lib/chat/Composer.svelte', '0.1s')}${toolStep('ft1-2', 'files.read', 'web/src/app.css', '0.1s')}</div></div>
        <article class="message"><div class="who">albedo</div><div class="prose"><p>first, one question before i touch the field styles.</p></div>${turnFoot({ tools: '2 tools', time: '7:12 am' })}</article>
      </div><button class="latest" aria-label="jump to the newest reply">${i('arrow-down')}<span class="n">back to latest</span><span class="unread"></span></button></div>
      <div class="dock" data-q-holder>${questionnaire('fq', {
        title: 'field edges',
        tabs: [],
        q: 'should every field get the edge, or only the composer?',
        options: [
          [
            'every field',
            'one rule; inputs, selects and the composer match',
            true,
          ],
          ['only the composer', 'smallest change'],
        ],
      })}</div>
      ${composerHTML('turn-cmp', { attachments: false })}
    </section></div>
  </div>`;
}
function runTurn(el, text, setRunning) {
  const log = $('#turn-log', el);
  const say = document.createElement('div');
  say.className = 'bubble-row';
  say.innerHTML = `<div class="bubble"></div><time>now</time>`;
  $('.bubble', say).textContent = text;
  log.append(say);
  const work = document.createElement('div');
  work.className = 'trace';
  work.setAttribute('aria-busy', 'true');
  work.innerHTML = `${traceHead('live-steps', true, 'working')}<div class="steps" id="live-steps"></div>`;
  log.append(work);
  enhance(work);
  window.lucide?.createIcons({ nodes: [work] });
  $('#win-face', el).innerHTML = liveFace;
  $('#row-face', el).innerHTML = liveFace;
  enhance($('#win-face', el));
  enhance($('#row-face', el));
  setRunning(true);
  const box = $('#live-steps', work),
    line = $('.text', work);
  let n = 0,
    tools = 0;
  const next = () => {
    const prev = box.lastElementChild;
    if (prev?.dataset.status === 'running') {
      prev.dataset.status = 'done';
      $('.status', prev).innerHTML = i('check');
      $('.sr-only', prev)?.remove();
      window.lucide?.createIcons({ nodes: [prev] });
    }
    if (n >= steps.length) return finish();
    const [kind, name, arg, ms] = steps[n++];
    const holder = document.createElement('div');
    if (kind === 'thought') {
      holder.innerHTML = thoughtStep(`ls-${n}`, arg, '1s');
    } else {
      tools++;
      holder.innerHTML = toolStep(`ls-${n}`, name, arg, '', {
        status: 'running',
      });
    }
    line.textContent = steps
      .slice(0, n)
      .map((step) => step[4])
      .join(' · ');
    const s = holder.firstElementChild;
    box.append(s);
    enhance(s);
    window.lucide?.createIcons({ nodes: [s] });
    setTimeout(next, ms);
  };
  const finish = () => {
    work.removeAttribute('aria-busy');
    $('.head', work).insertAdjacentHTML(
      'beforeend',
      `<button class="counts" aria-label="review these changes"><span class="plus">+3</span> <span class="minus">−2</span></button>`,
    );
    $('.line', work).setAttribute('aria-expanded', 'false');
    box.hidden = true;
    const art = document.createElement('article');
    art.className = 'message';
    art.innerHTML =
      '<div class="who">albedo</div><div class="prose"><p></p></div>';
    log.append(art);
    const p = $('.prose p', art);
    const words = answer.split(' ');
    let k = 0;
    const tick = setInterval(() => {
      p.textContent += (k ? ' ' : '') + words[k++];
      if (k >= words.length) {
        clearInterval(tick);
        done();
      }
    }, 45);
    const done = () => {
      art.insertAdjacentHTML(
        'beforeend',
        turnFoot({
          tools: `${tools} tools`,
          review:
            'review 1 file <span class="plus">+3</span><span class="minus">−2</span>',
          time: 'now',
        }),
      );
      window.lucide?.createIcons({ nodes: [art] });
      enhance(art);
      $('#win-face', el).innerHTML = '';
      $('#row-face', el).textContent = 'now';
      setRunning(false);
      const live = $('#turn-live', el);
      if (live) live.textContent = 'albedo replied';
    };
  };
  setTimeout(next, 500);
}

const settingsNav = [
  [
    ['providers', 'key-round'],
    ['pairing', 'smartphone'],
  ],
  [
    ['extensions', 'plug'],
    ['personas', 'user'],
  ],
  [
    ['appearance', 'palette'],
    ['layout', 'layout-panel-top'],
    ['notifications', 'bell'],
  ],
];
const seasons = [
  [
    '春',
    'haru',
    '#f6eff8',
    '#584a5c',
    '#6928bd',
    '#241c26',
    '#e1d1e7',
    '#ddb3ff',
  ],
  [
    '夏',
    'natsu',
    '#e9f4f8',
    '#3b545e',
    '#6526b9',
    '#132227',
    '#c0dde8',
    '#aea8ff',
  ],
  [
    '秋',
    'aki',
    '#f8f0e9',
    '#5d4c3c',
    '#581ca7',
    '#271d14',
    '#e8d3c1',
    '#d3a1ff',
  ],
  [
    '冬',
    'fuyu',
    '#f0f1f8',
    '#4a4e63',
    '#5e21b0',
    '#1c1e2a',
    '#d2d6eb',
    '#bbb8ff',
  ],
];
const inks = [
  ['fuji 藤', '#6928bd', '#ddb3ff'],
  ['sakura 桜', '#aa6e89', '#ffc5da'],
  ['botan 牡丹', '#b25d9d', '#fe8dc0'],
  ['sora 空', '#008bae', '#88d9eb'],
  ['tokiwa 常磐', '#009162', '#7bd6b6'],
  ['kaki 柿', '#fd5217', '#ffbb74'],
];
// a settings window: places on the left, the page on the right
export const settingsWindow = (current = 'appearance', page = appearancePage) =>
  `<section class="panel" data-selected aria-label="settings" style="display:flex; flex-direction:column; height:640px">
    <header><h2>settings</h2><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="window menu" data-tip="window menu">${i('ellipsis')}</button><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="focus window" data-tip="focus window">${i('maximize-corners')}</button><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="close window" data-tip="close window">${i('x')}</button></header>
    <div class="settings-frame" style="flex:1">
      <nav aria-label="settings"><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="hide sidebar" data-tip="hide sidebar">${i('panel-left')}</button>${settingsNav.map((group) => group.map(([n, ic]) => `<a class="item" href="#" data-set-nav ${n === current ? 'aria-current="page"' : ''}>${i(ic)}<span class="body"><span class="title">${n}</span></span></a>`).join('')).join('<hr>')}</nav>
      <div class="settings-pick"><select class="select-native" aria-label="settings page">${settingsNav
        .flat()
        .map(
          ([n]) => `<option ${n === current ? 'selected' : ''}>${n}</option>`,
        )
        .join('')}</select></div>
      <div class="settings-page">${page()}</div>
    </div>
  </section>`;
function appearancePage() {
  return `<header><h2>appearance</h2><span class="badge">browser + daemon</span><p>Choose the theme, colours, and type for this browser.</p></header>
    <section aria-labelledby="st-th"><h3 id="st-th">theme</h3>
      <div class="theme-cards" role="radiogroup" aria-labelledby="st-th" data-toggle-group>
        <button class="theme-card" role="radio" aria-checked="true"><span class="shot" data-split style="--shot-ink:#9a8f9e; --shot-accent:#6928bd"></span>system</button>
        <button class="theme-card" role="radio" aria-checked="false"><span class="shot" style="--shot-bg:#f7f3f8; --shot-ink:#9a8f9e; --shot-accent:#6928bd"></span>light</button>
        <button class="theme-card" role="radio" aria-checked="false"><span class="shot" style="--shot-bg:#2a2430; --shot-ink:#6f6475; --shot-accent:#ddb3ff"></span>dark</button>
      </div>
      <p class="note">currently <span class="mode-word"></span></p>
    </section>
    <hr>
    <section aria-labelledby="st-co"><h3 id="st-co">colours<span class="segmented" data-size="sm" role="radiogroup" aria-label="colours for" data-toggle-group><button role="radio" aria-checked="true">light</button><button role="radio" aria-checked="false">dark</button></span></h3>
      <div class="preset-tiles" role="radiogroup" aria-labelledby="st-co" data-toggle-group>${seasons.map(([k, n, lb, li, la, db, di, da], x) => `<button class="preset-tile" role="radio" aria-checked="${!x}" style="--l-bg:${lb}; --l-ink:${li}; --l-accent:${la}; --d-bg:${db}; --d-ink:${di}; --d-accent:${da}"><span class="kanji" aria-hidden="true">${k}</span>${n}</button>`).join('')}</div>
      <div class="accent-picks" role="radiogroup" aria-label="accent" data-toggle-group>${inks.map(([n, l, dk], x) => `<button class="accent-pick" role="radio" aria-checked="${!x}" aria-label="accent ${n}" data-tip="${n}" style="--l:${l}; --d:${dk}"></button>`).join('')}</div>
      <button class="settings-row">custom colours${i('chevron-right')}</button>
    </section>
    <hr>
    <section aria-labelledby="st-tx"><h3 id="st-tx">text</h3>
      <div class="field" style="max-width:360px"><label class="label" for="st-c">chrome text</label><div class="slider-row"><input id="st-c" type="range" class="slider" min="10" max="20" value="13" data-format="{}px"><output></output></div></div>
      <div class="field" data-inline><label class="label" for="st-cv">canvas text at its own size</label><input type="checkbox" role="switch" class="switch" id="st-cv"><p class="help">set a separate size for text inside canvas windows.</p></div>
      <button class="btn" disabled style="justify-self:start">default sizes</button>
      <div><button class="settings-row">font families${i('chevron-right')}</button><button class="settings-row">motion${i('chevron-right')}</button></div>
    </section>
    <hr>
    <section><div class="field"><label class="label" for="st-name">assistant name</label><input class="input" id="st-name" value="albedo"><p class="help">shared by all clients on this daemon</p></div>
      <p class="note">colours from <a href="https://madoromi.moonwit.ch/">madoromi 微睡</a> by samhain, inks of pilot iroshizuku</p></section>`;
}
function settingsPage() {
  return `<header class="doc-head"><h1>settings</h1><p class="lede">a settings window: places on the left, one page of sections on the right, and changes that apply as you make them.</p></header>
  ${settingsWindow()}`;
}

function schedulePage() {
  return `<header class="doc-head"><h1>schedule a prompt</h1><p class="lede">a form that sends a message for you later: the words, once or on repeat, and when. what you made shows up as a list you can change.</p></header>
  <div style="display:grid; grid-template-columns:minmax(0,1fr) minmax(0,1fr); gap:20px; align-items:start">
    <form class="card" id="sch-form" style="gap:16px">
      <div class="field"><label class="label" for="sch-t">what to say</label><textarea class="textarea" id="sch-t" required placeholder="summarise what changed in albedo overnight" aria-describedby="sch-e"></textarea><p class="error" id="sch-e" hidden>${i('circle-alert')}write what albedo should be told</p></div>
      <div class="field"><span class="label" id="sch-k">how often</span><div class="segmented" role="radiogroup" aria-labelledby="sch-k" data-toggle-group id="sch-kind" style="width:max-content"><button role="radio" aria-checked="true" value="once">once</button><button role="radio" aria-checked="false" value="every">every…</button></div></div>
      <div class="field" id="sch-when"><span class="label" id="sch-wl">on</span><button type="button" class="btn" style="justify-content:flex-start" data-popover aria-controls="sch-pane" aria-labelledby="sch-wl sch-v">${i('calendar')}<span id="sch-v">tomorrow at 9:00</span></button></div>
      <div class="field" id="sch-every" hidden><label class="label" for="sch-i">every</label><select class="select-native" id="sch-i" style="max-width:200px"><option>hour</option><option selected>day</option><option>week</option></select></div>
      <footer style="justify-content:flex-start"><button class="btn" data-variant="primary" type="submit">${i('clock')}schedule it</button></footer>
    </form>
    <div class="pane" id="sch-pane" aria-label="pick a day" data-pad style="max-width:none"><div class="calendar" id="sch-cal" data-future></div></div>
    <section class="card" aria-labelledby="sch-lt"><header><h2 id="sch-lt" style="margin:0; font-size:14px">scheduled</h2></header><div id="sch-list" role="list" style="display:grid; gap:1px"></div><div class="empty" id="sch-empty" style="padding:24px"><span class="face" aria-hidden="true">(－ω－) zz</span><p>nothing scheduled. albedo only speaks when spoken to.</p></div></section>
  </div>`;
}

function pairingPage() {
  const qr = Array.from({ length: 25 * 25 }, (_, n) => {
    const x = n % 25,
      y = (n / 25) | 0;
    const f = (x < 7 && y < 7) || (x > 17 && y < 7) || (x < 7 && y > 17);
    const fx = x > 17 ? x - 18 : x,
      fy = y > 17 ? y - 18 : y;
    const ring =
      f &&
      (fx === 0 ||
        fx === 6 ||
        fy === 0 ||
        fy === 6 ||
        (fx > 1 && fx < 5 && fy > 1 && fy < 5));
    return f ? ring : (x * 7 + y * 13 + x * y) % 5 < 2;
  });
  const code = `<svg class="qr" viewBox="-2 -2 29 29" width="168" height="168" role="img" aria-label="invitation QR code" shape-rendering="crispEdges"><rect x="-2" y="-2" width="29" height="29" fill="#fff"/>${qr.map((on, n) => (on ? `<rect x="${n % 25}" y="${(n / 25) | 0}" width="1" height="1" fill="#000"/>` : '')).join('')}</svg>`;
  return `<header><h2>pairing</h2><span class="badge">shared daemon</span><p>Invite apps to connect to this computer or remove a pairing.</p></header>
    <section class="pairing">
      <div class="group-head"><p class="state"><span class="badge" data-tone="success"><span class="dot"></span>pairing is on</span><span class="sub">paired apps can connect to this computer</span></p><button class="btn" data-size="sm">disable</button></div>
      <form class="group" id="pair-form"><h3>invite an app</h3>
        <div class="field"><label class="label" for="pr-name">name <span class="opt">optional</span></label><input class="input" id="pr-name" placeholder="work laptop" maxlength="80"></div>
        <div class="addresses"><div class="field"><label class="label" for="pr-web">web address</label><input class="input" id="pr-web" type="url" placeholder="https://app.albedo.sh"></div><div class="field"><label class="label" for="pr-relay">relay <span class="opt">chosen when you pair</span></label><input class="input" id="pr-relay" type="url" placeholder="closest public relay"></div></div>
        <div class="inline"><button class="btn" data-variant="primary" type="submit">create invitation</button><span class="sub">pairs one app · lasts five minutes · replaces the last invitation</span></div>
      </form>
      <div class="card" id="pair-invite" hidden><div class="head"><strong>invitation ready</strong><span class="badge">expires 7:22 am</span></div>
        <div class="inline"><input class="input grow" data-mono readonly aria-label="invitation link" value="https://app.albedo.sh/#pair=k4m9z2q7"><button class="btn" type="button">${i('copy')}copy link</button><a class="btn" href="#" >${i('external-link')}open link</a></div>
        ${code}
      </div>
    </section>
    <hr>
    <section class="pairing"><div class="group-head"><h3>paired apps</h3><button class="btn" data-variant="ghost" data-size="sm">${i('refresh-cw')}refresh</button></div>
      <ul class="cards" id="pair-list"><li class="sub">nothing is paired with this computer yet.</li></ul>
    </section>`;
}
function pairPage() {
  return `<header class="doc-head"><h1>pair a device</h1><p class="lede">bring a phone or another browser onto this computer's albedo: an invitation as a link and a code, and the list of what is paired.</p>
    <div class="demo-row"><button class="btn" id="pair-sim">${i('smartphone')}the phone opens the link</button></div></header>
  ${settingsWindow('pairing', pairingPage)}`;
}

export default [
  {
    group: F,
    id: 'a-turn',
    title: 'a turn',
    lede: 'the conversation parts, together',
    render: turnPage,
    after(el) {
      el.insertAdjacentHTML(
        'beforeend',
        '<span class="sr-only" aria-live="polite" id="turn-live"></span>',
      );
      const c = composer($('#turn-cmp', el), {
        onSend: (text, { setRunning }) => runTurn(el, text, setRunning),
      });
      const dock = $('.dock', el);
      // the answer leaves the dock as your message, and albedo carries on
      dock.addEventListener(
        'submit',
        (e) => {
          e.preventDefault();
          e.stopPropagation();
          const picked = $('input:checked', dock);
          if (!picked) return;
          const choice = picked.closest('.choice');
          const text =
            $('.title', choice)?.textContent || $('.input', choice).value;
          dock.remove();
          runTurn(el, text, c.setRunning);
        },
        true,
      );
      $('#play-turn', el).addEventListener('click', () => {
        if (!dock.isConnected) return;
        $('.choice .radio', dock).checked = true;
        $('form', dock).requestSubmit();
      });
    },
  },
  {
    group: F,
    id: 'settings',
    title: 'settings',
    lede: 'places, sections and switches',
    render: settingsPage,
    after(el) {
      $$('[data-set-nav]', el).forEach((a) =>
        a.addEventListener('click', (e) => {
          e.preventDefault();
          $$('[data-set-nav]', el).forEach((x) =>
            x.removeAttribute('aria-current'),
          );
          a.setAttribute('aria-current', 'page');
        }),
      );
    },
  },
  {
    group: F,
    id: 'find-anything',
    title: 'find anything',
    lede: 'the command palette over the board',
    render:
      () => `<header class="doc-head"><h1>find anything</h1><p class="lede">the palette is how most things get found: sessions, views, settings, actions. it opens with ⌘K from anywhere, takes no time to appear, and goes back to where you were.</p></header>
    <div class="stage" data-tall><div class="empty"><span class="face" aria-hidden="true">(・ω・)ﾉ</span><h3>an empty board</h3><div class="actions"><button class="btn" id="fa-open">open a session <kbd>⌘K</kbd></button><button class="btn" data-variant="primary">new session <kbd>S</kbd></button></div></div></div>
    <h2>the palette</h2>
    <div class="stage"><div class="palette" role="dialog" aria-label="command palette">
      <div class="head">${i('search')}<input placeholder="open a session or run a command…" aria-label="open a session or run a command…"><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="filter options" data-tip="filter sessions">${i('filter')}</button></div>
      <div class="chips" aria-label="session filters"><button class="btn chip" data-size="sm"><span class="token">-is:children</span></button><button class="btn chip" data-size="sm"><span class="token">-is:empty</span></button></div>
      <div class="list" role="listbox" aria-label="results">${[
        ['session', 'design system', 'albedo · 2m', ''],
        ['session', 'mcp editor parity', 'albedo · 2h', ''],
        ['session', 'ghostty light mode', 'dotfiles · 5h', ''],
        ['session', 'new', '', 'S'],
        ['terminal', 'new', '', 'T'],
        ['board', 'new', '', 'B'],
        ['settings', 'open', '', '⌘,'],
        ['theme', 'dark', '', ''],
      ]
        .map(
          ([c, l, d, k], n) =>
            `<div class="row" role="option" aria-selected="${!n}"><span class="label"><span class="category">${c}:</span> ${l}</span>${d ? `<span class="detail">${d}</span>` : ''}${k ? `<kbd>${k}</kbd>` : ''}</div>`,
        )
        .join('')}</div>
    </div></div>`,
    after(el) {
      $('#fa-open', el).addEventListener('click', () =>
        $('#open-search').click(),
      );
    },
  },
  {
    group: F,
    id: 'pair-a-device',
    title: 'pair a device',
    lede: 'an invitation and the paired list',
    render: pairPage,
    after(el) {
      $('#pair-form', el).addEventListener('submit', (e) => {
        e.preventDefault();
        $('#pair-invite', el).hidden = false;
      });
      $('#pair-sim', el).addEventListener('click', () => {
        $('#pair-invite', el).hidden = true;
        $('#pair-list', el).innerHTML =
          `<li class="card"><div class="head"><strong>ana's phone</strong><div class="inline"><button class="btn" data-size="sm">rename</button><button class="btn" data-variant="danger" data-size="sm">remove</button></div></div><p class="sub">paired today · last connected just now</p></li>`;
        toast({ title: "paired ana's phone", tone: 'success' });
      });
    },
  },
  {
    group: F,
    id: 'schedule',
    title: 'schedule a prompt',
    lede: 'a form, a date picker and a list',
    render: schedulePage,
    after(el) {
      const c = calendar($('#sch-cal', el), {
        value: new Date(Date.now() + 864e5),
        onPick: (d) => {
          $('#sch-v', el).textContent =
            d
              .toLocaleDateString('en', {
                weekday: 'long',
                month: 'short',
                day: 'numeric',
              })
              .toLowerCase() + ' at 9:00';
          $('#sch-pane', el)._close();
        },
      });
      $('#sch-kind', el).addEventListener('change', (e) => {
        $('#sch-every', el).hidden = e.detail !== 'every';
        $('#sch-wl', el).textContent = e.detail === 'every' ? 'starting' : 'on';
      });
      const list = $('#sch-list', el);
      const empty = () => {
        $('#sch-empty', el).hidden = list.children.length > 0;
      };
      empty();
      $('#sch-form', el).addEventListener('submit', (e) => {
        e.preventDefault();
        const t = $('#sch-t', el),
          err = $('#sch-e', el);
        if (!t.value.trim()) {
          t.setAttribute('aria-invalid', 'true');
          err.hidden = false;
          t.focus();
          return;
        }
        t.removeAttribute('aria-invalid');
        err.hidden = true;
        const every = !$('#sch-every', el).hidden;
        const when = every
          ? `every ${$('#sch-i', el).value}, from ${$('#sch-v', el).textContent}`
          : $('#sch-v', el).textContent;
        const row = document.createElement('div');
        row.className = 'item';
        row.setAttribute('role', 'listitem');
        row.innerHTML = `${i(every ? 'repeat' : 'clock')}<span class="body"><span class="title"></span><span class="desc"></span></span><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="delete">${i('trash-2')}</button>`;
        $('.title', row).textContent = t.value.trim();
        $('.desc', row).textContent = when;
        list.prepend(row);
        window.lucide?.createIcons({ nodes: [row] });
        $('button', row).addEventListener('click', () => {
          row.remove();
          empty();
          toast({
            title: 'unscheduled',
            icon: 'trash-2',
            action: {
              label: 'undo',
              run: () => {
                list.prepend(row);
                empty();
              },
            },
          });
        });
        t.value = '';
        empty();
        toast({ title: 'scheduled', desc: when, tone: 'success' });
      });
    },
  },
];
