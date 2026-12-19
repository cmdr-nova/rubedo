import { icon as i } from './kit.js';
import {
  $,
  $$,
  toast,
  composer,
  enhance,
  openDialog,
  closeDialog,
  calendar,
} from './components.js';
import { traceHTML, codeDiff, att, composerHTML } from './p-conversation.js';

const F = 'flows';
const chev = i('chevron-right').replace('<i ', '<i class="chev" ');
const liveFace = `<span class="face-live face" role="img" aria-label="working"><span data-on>(・ω・)</span><span>(・ω・)ノ</span><span>(・ω・)~</span><span>(・ω・)ゞ</span></span>`;
const rail = (
  current = 'design system',
) => `<aside class="sidebar" aria-label="sessions">
  <header><span class="face" aria-hidden="true">✦</span><span class="wordmark brand-ink">albedo</span></header>
  <label class="input-group" style="--h-md:30px">${i('search')}<input placeholder="filter sessions" aria-label="filter sessions"><kbd>/</kbd></label>
  <nav aria-label="sessions">
    <div class="item-group" role="group" aria-labelledby="fr-p"><div class="heading" id="fr-p">pinned</div>
      <a class="item" href="#" data-nav aria-current="page" id="row-current">${i('message-square')}<span class="body"><span class="title">${current}</span></span><span class="meta" id="row-face"></span></a>
      <a class="item" href="#" data-nav>${i('message-square')}<span class="body"><span class="title">bonsai cache tuning</span></span><span class="unread" aria-label="unread"></span></a></div>
    <div class="item-group" role="group" aria-labelledby="fr-t"><div class="heading" id="fr-t">today</div>
      <a class="item" href="#" data-nav>${i('git-branch')}<span class="body"><span class="title">mcp editor parity</span></span><span class="meta">2h</span></a>
      <a class="item" href="#" data-nav>${i('message-square')}<span class="body"><span class="title">ghostty light mode</span></span><span class="meta">5h</span></a>
      <a class="item" href="#" data-nav>${i('terminal')}<span class="body"><span class="title">valefar rebuild</span></span><span class="meta">6h</span></a></div>
  </nav>
  <footer><button class="btn" data-variant="ghost" data-size="sm" style="flex:1; justify-content:flex-start">${i('plus')}new session</button></footer>
</aside>`;
const steps = [
  [
    'thought',
    'brain',
    "the dark theme's field is close to the surface; checking the edge there…",
    1200,
  ],
  ['tool', 'files.find', '--edge web/src/lib', 900],
  ['tool', 'files.edit', 'web/src/lib/chat/Composer.svelte', 1100, true],
  ['tool', 'run', 'npm --prefix web run check', 1600],
];
const answer =
  'the composer had no edge in dark mode, so on a dark field it vanished. it now uses the edge token like every field, 3:1 against the window, and the check passes.';

function turnPage() {
  return `<header class="doc-head"><h1>a turn</h1><p class="lede">a whole turn, made of the parts: the rail, a window, bubbles, a trace that grows as albedo works, a code change, a questionnaire, the composer. write something and press enter, or play it.</p>
    <div class="demo-row"><button class="btn" data-variant="primary" id="play-turn">${i('play')}play a turn</button><span class="help">or type in the composer below</span></div></header>
  <div class="flow-frame">${rail()}
    <div class="board"><section class="panel" aria-label="design system">
      <header><h2>design system <span class="where">in albedo</span></h2><span id="win-face"></span><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="open a terminal" data-tip="open a terminal">${i('terminal')}</button><button class="btn" data-variant="ghost" data-size="sm" data-icon data-menu aria-controls="win-menu" aria-label="session menu" data-tip="session menu">${i('ellipsis')}</button></header>
      <div class="pane" role="menu" id="win-menu" aria-label="session"><div class="item" role="menuitem">${i('pencil')}<span class="body"><span class="title">rename</span></span></div><div class="item" role="menuitem">${i('git-fork')}<span class="body"><span class="title">fork</span></span></div><hr><div class="item" role="menuitem" data-tone="danger">${i('archive')}<span class="body"><span class="title">archive</span></span></div></div>
      <div class="scroller chat"><div class="log" role="log" aria-label="conversation" tabindex="0" id="turn-log">
        <div class="sep-label" role="separator" aria-label="today">today</div>
        <div class="bubble-row"><div class="bubble">the composer disappears in dark mode, can you look?</div><time>7:10 am</time></div>
        <article class="message"><div class="who">albedo <time>7:12 am</time></div>${traceHTML('ft1', false)}<div class="prose"><p>first, one question before i touch the field styles:</p></div></article>
        <div data-q-holder><form class="questionnaire" aria-labelledby="fq-q"><fieldset class="fieldset"><legend class="q" id="fq-q">should every field get the edge, or only the composer?</legend><div class="options">
          <label class="choice"><input type="radio" class="radio" name="fq"><span><span class="title">every field</span><span class="badge" data-tone="accent">recommended</span><span class="desc">one rule; inputs, selects and the composer match</span></span><kbd class="key">1</kbd></label>
          <label class="choice"><input type="radio" class="radio" name="fq"><span><span class="title">only the composer</span><span class="desc">smallest change</span></span><kbd class="key">2</kbd></label></div></fieldset>
          <footer><span class="hint"><kbd>1</kbd> <kbd>2</kbd> to pick</span><button class="btn" data-variant="ghost" type="button">skip</button><button class="btn" data-variant="primary" type="submit" disabled>answer</button></footer></form></div>
      </div><button class="latest" aria-label="jump to the newest reply">${i('arrow-down')}<span class="n">new reply</span><span class="unread"></span></button></div>
      ${composerHTML('turn-cmp')}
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
  const art = document.createElement('article');
  art.className = 'message';
  art.setAttribute('aria-busy', 'true');
  art.innerHTML = `<div class="who">albedo</div><div class="trace"><button class="line" data-disclosure aria-expanded="true" aria-controls="live-steps">${chev}<span class="sum">working</span><span class="took">0s</span></button><div class="steps" id="live-steps"></div></div><div class="prose"><p></p></div>`;
  log.append(art);
  enhance(art);
  window.lucide?.createIcons({ nodes: [art] });
  $('#win-face', el).innerHTML = liveFace;
  $('#row-face', el).innerHTML = liveFace;
  enhance($('#win-face', el));
  enhance($('#row-face', el));
  setRunning(true);
  const box = $('#live-steps', art),
    sum = $('.sum', art),
    took = $('.took', art);
  const t0 = Date.now();
  const clock = setInterval(
    () => (took.textContent = `${Math.round((Date.now() - t0) / 1000)}s`),
    500,
  );
  let n = 0,
    tools = 0;
  const next = () => {
    if (n > 0) {
      const prev = box.lastElementChild;
      if (prev?.dataset.status === 'running') {
        prev.dataset.status = 'done';
        $('.status', prev).innerHTML = i('check');
        window.lucide?.createIcons({ nodes: [prev] });
      }
    }
    if (n >= steps.length) return finish();
    const [kind, name, summary, ms, diff] = steps[n++];
    const s = document.createElement('div');
    s.className = 'step';
    if (kind === 'thought') {
      s.dataset.kind = 'thought';
      s.innerHTML = `<div class="line" style="cursor:default">${i('brain')}<span class="summary" style="font-family:var(--sans)">${summary}</span></div>`;
    } else {
      tools++;
      s.dataset.status = 'running';
      s.innerHTML = `<button class="line" data-disclosure aria-expanded="${!!diff}" aria-controls="ls-${n}"><span class="status"><span class="spinner" data-size="sm" role="status" aria-label="running"></span></span><span class="name">${name}</span><span class="summary">${summary}</span></button><div class="detail" id="ls-${n}" ${diff ? '' : 'hidden'}>${diff ? codeDiff : ''}</div>`;
    }
    box.append(s);
    enhance(s);
    window.lucide?.createIcons({ nodes: [s] });
    sum.textContent = `working · ${tools} tool${tools === 1 ? '' : 's'}`;
    setTimeout(next, ms);
  };
  const finish = () => {
    clearInterval(clock);
    const secs = Math.round((Date.now() - t0) / 1000);
    sum.textContent = `worked for ${secs}s · ran ${tools} tools`;
    $('.line', art).setAttribute('aria-expanded', 'false');
    box.hidden = true;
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
      art.removeAttribute('aria-busy');
      art.insertAdjacentHTML(
        'beforeend',
        `<footer class="turn-foot"><span class="face" aria-hidden="true">(・ω・)ノ</span><button class="chip-link">${i('git-compare')}review 1 file <span class="plus">+3</span><span class="minus">−2</span></button><time>now</time><span class="actions"><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="copy" data-tip="copy">${i('copy')}</button><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="fork from here" data-tip="fork from here">${i('git-fork')}</button></span></footer>`,
      );
      window.lucide?.createIcons({ nodes: [art] });
      enhance(art);
      $('#win-face', el).innerHTML = '';
      $('#row-face', el).innerHTML =
        '<span class="unread" aria-label="unread"></span>';
      setRunning(false);
      const live = $('#turn-live', el);
      if (live) live.textContent = 'albedo replied';
    };
  };
  setTimeout(next, 500);
}

const settingsNav = [
  ['appearance', 'palette'],
  ['sidebar', 'panel-left'],
  ['chat windows', 'message-square'],
  ['providers', 'key-round'],
  ['extensions', 'plug'],
  ['webhooks', 'webhook'],
];
function settingsPage() {
  return `<header class="doc-head"><h1>settings</h1><p class="lede">a settings window: a list of places, a page of grouped fields, changes that apply at once where they can, and a save bar for the ones that cannot.</p></header>
  <section class="panel" aria-label="settings" style="display:grid; grid-template-columns:200px 1fr; height:640px">
    <nav aria-label="settings" style="background:var(--rail); padding:10px; display:grid; align-content:start; gap:1px">${settingsNav.map(([n, ic], k) => `<a class="item" href="#" data-set-nav ${k ? '' : 'aria-current="page"'}>${i(ic)}<span class="body"><span class="title">${n}</span></span></a>`).join('')}</nav>
    <div style="display:flex; flex-direction:column; min-height:0">
      <div class="scroll-area" style="flex:1; padding:24px 28px; display:grid; gap:22px; align-content:start">
        <div><h2 style="margin:0; font-size:20px">appearance</h2><p class="help" style="margin:4px 0 0">for this browser; the assistant name is for every client</p></div>
        <div class="field"><label class="label" for="st-name">assistant name</label><input class="input" id="st-name" value="albedo" style="max-width:320px" data-dirty><p class="help">shown above replies in web and terminal clients</p></div>
        <div class="field"><span class="label" id="st-th">theme</span><div class="segmented" role="radiogroup" aria-labelledby="st-th" data-toggle-group style="width:max-content"><button role="radio" aria-checked="false">light</button><button role="radio" aria-checked="false">dark</button><button role="radio" aria-checked="true">follow the system</button></div></div>
        <div class="field" style="max-width:360px"><label class="label" for="st-c">contrast</label><div class="slider-row"><input id="st-c" type="range" class="slider" value="45"><output></output></div><p class="help">text and edges never drop under their floor</p></div>
        <hr class="sep">
        <div class="field" data-inline style="max-width:520px"><label class="label" for="st-f">animate session faces</label><input type="checkbox" role="switch" class="switch" id="st-f" checked><p class="help">faces hold still under reduced motion either way</p></div>
        <div class="field" data-inline style="max-width:520px"><label class="label" for="st-t">collapse traces</label><input type="checkbox" role="switch" class="switch" id="st-t" checked><p class="help">fold thinking and tools into one line per turn</p></div>
        <div class="field" style="max-width:260px"><label class="label" for="st-s">sidebar</label><select class="select-native" id="st-s" data-dirty><option>on the left</option><option>on the right</option></select></div>
        <div class="accordion" style="max-width:520px"><details><summary>custom colours <span class="note">ground, ink, accent</span>${chev}</summary><div class="content"><div class="alert" data-tone="neutral">${i('info')}<div class="title">three colours make the theme</div><div class="body">the design system pages let you try them live.</div></div></div></details></div>
      </div>
      <div id="savebar" hidden style="display:flex; gap:8px; align-items:center; padding:10px 16px; border-top:1px solid var(--line); background:var(--surface)"><span class="help" style="flex:1">2 changes wait to be saved</span><button class="btn" data-variant="ghost" id="st-revert">revert</button><button class="btn" data-variant="primary" id="st-save">save</button></div>
    </div>
  </section>`;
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

function pairPage() {
  const qr = Array.from({ length: 21 * 21 }, (_, n) => {
    const x = n % 21,
      y = (n / 21) | 0;
    const f = (x < 7 && y < 7) || (x > 13 && y < 7) || (x < 7 && y > 13);
    const ring =
      f &&
      (x % 14 === 0 ||
        x % 14 === 6 ||
        y % 14 === 0 ||
        y % 14 === 6 ||
        (x % 14 > 1 && x % 14 < 5 && y % 14 > 1 && y % 14 < 5));
    return f ? ring : (x * 7 + y * 13 + x * y) % 5 < 2;
  });
  const svg = `<svg viewBox="0 0 21 21" width="168" height="168" role="img" aria-label="pairing code as a qr code" shape-rendering="crispEdges" style="background:#fff; padding:8px; border-radius:12px">${qr.map((on, n) => (on ? `<rect x="${n % 21}" y="${(n / 21) | 0}" width="1" height="1" fill="#1a1a1a"/>` : '')).join('')}</svg>`;
  return `<header class="doc-head"><h1>pair a device</h1><p class="lede">bring a phone onto this computer's albedo: an empty state that says what pairing does, a dialog with the code two ways, and what the phone sees.</p></header>
  <div class="stage" data-tall><div class="on-surface" style="width:min(460px,100%)" id="pair-home"><div class="empty"><span class="face" aria-hidden="true">(・ω・)ノ</span><h2 style="margin:0; font-size:16px">no other devices yet</h2><p>pair a phone or another browser to read and answer your sessions from it. it connects straight to this computer.</p><div class="actions"><button class="btn" data-variant="primary" data-open-dialog="pair-dlg">${i('smartphone')}pair a device</button></div></div></div></div>
  <dialog class="dialog" id="pair-dlg" aria-labelledby="pair-t" aria-describedby="pair-d">
    <header><h2 id="pair-t">pair a device</h2><p id="pair-d">open albedo on the phone and scan this, or type the code. it works for 10 minutes.</p></header>
    <div class="body" style="justify-items:center">${svg}<div class="sep-label" style="width:100%">or type</div><div class="otp" aria-label="pairing code" role="group"><span class="cell">k</span><span class="cell">4</span><span class="cell">m</span><span class="gap" aria-hidden="true">–</span><span class="cell">9</span><span class="cell">z</span><span class="cell">2</span></div>
      <div style="display:flex; gap:8px; align-items:center; color:var(--muted)" role="status"><span class="spinner" data-size="sm"></span>waiting for the phone</div></div>
    <footer><button class="btn" data-variant="ghost" data-close>cancel</button><button class="btn" id="pair-sim">${i('smartphone')}pretend the phone scanned it</button></footer>
  </dialog>
  <h2>on the phone</h2>
  <div class="stage"><div class="on-surface" style="width:300px; display:grid; gap:16px"><div class="field"><label class="label" for="ph-otp">pairing code</label><div class="otp" data-pattern="alnum"><input id="ph-otp" autocomplete="one-time-code" aria-describedby="ph-h"><span class="cell"></span><span class="cell"></span><span class="cell"></span><span class="gap" aria-hidden="true">–</span><span class="cell"></span><span class="cell"></span><span class="cell"></span></div><p class="help" id="ph-h">try k4m9z2</p></div><div class="field"><label class="label" for="ph-name">name this device</label><input class="input" id="ph-name" value="ana's phone"></div><button class="btn" data-variant="primary" data-size="lg" id="ph-go" disabled>pair</button></div></div>`;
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
      $('#play-turn', el).addEventListener('click', () => {
        const ta = $('#turn-cmp textarea', el);
        ta.value = 'and check the composer in dark mode too';
        ta.dispatchEvent(new Event('input'));
        $('#turn-cmp .send', el).click();
      });
    },
  },
  {
    group: F,
    id: 'settings',
    title: 'settings',
    lede: 'fields, switches and a save bar',
    render: settingsPage,
    after(el) {
      const bar = $('#savebar', el);
      let dirty = 0;
      $$('[data-dirty]', el).forEach((f) =>
        f.addEventListener('change', () => {
          dirty++;
          bar.hidden = false;
          $('.help', bar).textContent =
            `${dirty} change${dirty === 1 ? '' : 's'} wait to be saved`;
        }),
      );
      $('#st-save', el).addEventListener('click', () => {
        bar.hidden = true;
        dirty = 0;
        toast({
          title: 'saved',
          desc: 'every client sees the new name',
          tone: 'success',
        });
      });
      $('#st-revert', el).addEventListener('click', () => {
        bar.hidden = true;
        dirty = 0;
        $('#st-name', el).value = 'albedo';
      });
      $$('[role="switch"]', el).forEach((s) =>
        s.addEventListener('change', () =>
          toast({
            title: `${s.closest('.field').querySelector('.label').textContent} ${s.checked ? 'on' : 'off'}`,
            duration: 2000,
          }),
        ),
      );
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
      () => `<header class="doc-head"><h1>find anything</h1><p class="lede">the palette is how most things get found: sessions, views, settings, actions. it opens with ⌘K or / from anywhere, takes no time to appear, and goes back to where you were.</p></header>
    <div class="stage" data-tall><div class="empty"><span class="face" aria-hidden="true">(・ω・)</span><h2 style="margin:0; font-size:16px">an empty board</h2><p>open a session to start. windows can sit anywhere.</p><div class="actions"><button class="btn" id="fa-open">open a session <kbd>⌘K</kbd></button><button class="btn" data-variant="primary">new session</button></div></div></div>
    <p>this site's search is the palette. press <kbd>⌘K</kbd> now and type <b>dia</b>.</p>`,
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
    lede: 'empty state, dialog, otp',
    render: pairPage,
    after(el) {
      $('#pair-sim', el).addEventListener('click', () => {
        closeDialog($('#pair-dlg', el));
        $('#pair-home', el).innerHTML =
          `<div class="item" data-raised>${i('smartphone')}<span class="body"><span class="title">ana's phone</span><span class="desc">paired just now · safari on ios</span></span><span class="badge" data-tone="success">${i('check')}connected</span></div>`;
        window.lucide?.createIcons({ nodes: [$('#pair-home', el)] });
        toast({ title: "paired ana's phone", tone: 'success' });
      });
      const box = $('#ph-otp', el).closest('.otp');
      box.addEventListener('complete', (e) => {
        const ok = e.detail === 'k4m9z2';
        box.toggleAttribute('aria-invalid', !ok);
        $('#ph-go', el).disabled = !ok;
      });
      $('#ph-otp', el).addEventListener('input', () => {
        if ($('#ph-otp', el).value.length < 6) {
          box.removeAttribute('aria-invalid');
          $('#ph-go', el).disabled = true;
        }
      });
      $('#ph-go', el).addEventListener('click', () =>
        toast({
          title: 'paired',
          desc: $('#ph-name', el).value,
          tone: 'success',
        }),
      );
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
