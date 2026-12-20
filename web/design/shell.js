import { mount, unmount } from 'svelte';
import { theme, presets, applyCurrent, seeds } from './state.js';
import { codeBlock, dedent, icon, esc } from './kit.js';
import {
  enhance,
  openDialog,
  closeDialog,
  toast,
  $,
  $$,
} from './components.js';
import { pages, groups } from './pages.js';

function themeControls() {
  const mode = $('#mode');
  $$('[role="radio"]', mode).forEach((b) =>
    b.setAttribute('aria-checked', b.value === theme.mode),
  );
  mode.addEventListener('change', (e) => {
    theme.mode = e.detail;
    applyCurrent();
  });
  const row = $('#presets');
  const draw = () => {
    row.innerHTML =
      Object.entries(presets)
        .map(
          ([k, p]) =>
            `<button class="preset" aria-pressed="${theme.preset === k}" data-preset="${k}"><span class="dots" aria-hidden="true"><i style="background:${p[theme.mode].bg}"></i><i style="background:${p[theme.mode].fg}"></i><i style="background:${p[theme.mode].accent}"></i></span>${p.name}</button>`,
        )
        .join('') +
      (theme.preset === 'custom'
        ? `<button class="preset" aria-pressed="true" data-preset="custom"><span class="dots" aria-hidden="true"><i style="background:${seeds().accent}"></i></span>yours</button>`
        : '');
  };
  draw();
  row.addEventListener('click', (e) => {
    const b = e.target.closest('[data-preset]');
    if (!b) return;
    theme.preset = b.dataset.preset;
    applyCurrent();
    draw();
  });
  document.addEventListener('themechange', draw);
  const c = $('#contrast');
  c.value = theme.contrast;
  c.dispatchEvent(new Event('input'));
  c.addEventListener('input', () => {
    theme.contrast = +c.value;
    applyCurrent();
  });
  const ts = $('#textsize');
  ts.value = theme.text;
  ts.addEventListener('input', () => {
    theme.text = +ts.value;
    applyCurrent();
  });
}

// ─── navigation ───
function partsIndex() {
  const gs = groups.filter(
    (g) => !['start', 'foundations', 'flows'].includes(g.id),
  );
  return (
    `<header class="doc-head"><h1>every part</h1><p class="lede">${pages.filter((p) => gs.some((g) => g.id === p.group)).length} parts. the ones with a dot are albedo's own: the parts of a conversation that no general kit has.</p></header>` +
    gs
      .map(
        (g) =>
          `<section class="toc-group"><h2>${g.title}</h2><div class="toc">${pages
            .filter((p) => p.group === g.id)
            .map(
              (p) =>
                `<a href="#/${p.group}/${p.id}">${p.title}${p.isNew ? '<span class="new" aria-label="albedo\'s own"></span>' : ''}</a>`,
            )
            .join('')}</div></section>`,
      )
      .join('')
  );
}
pages.find((p) => p.id === 'parts').render = partsIndex;
const order = groups.flatMap((g) => pages.filter((p) => p.group === g.id));
const href = (p) => `#/${p.group}/${p.id}`;
function navHTML(filter = '') {
  const q = filter.trim().toLowerCase();
  return (
    groups
      .map((g) => {
        const items = pages.filter(
          (p) =>
            p.group === g.id &&
            (!q ||
              p.title.includes(q) ||
              (p.lede || '').toLowerCase().includes(q)),
        );
        if (!items.length) return '';
        return `<div class="item-group" role="group" aria-labelledby="ng-${g.id}"><div class="heading" id="ng-${g.id}">${g.title}</div>${items.map((p) => `<a class="item" href="${href(p)}" data-id="${p.group}/${p.id}"><span class="body"><span class="title">${p.title}</span></span>${p.isNew ? '<span class="new" title="albedo\'s own"></span>' : ''}</a>`).join('')}</div>`;
      })
      .join('') ||
    `<p class="help" style="padding:8px">no part is called that</p>`
  );
}
function drawNav() {
  const f = $('#nav-filter').value;
  $('#nav').innerHTML = navHTML(f);
  $('#nav-sheet-body').innerHTML =
    `<nav aria-label="parts" class="sidebar" style="width:auto; padding:0; background:none">${navHTML()}</nav>`;
  markCurrent();
}
function markCurrent() {
  const cur = location.hash.slice(2) || 'start/home';
  $$('.item[data-id]').forEach((a) =>
    a.dataset.id === cur
      ? a.setAttribute('aria-current', 'page')
      : a.removeAttribute('aria-current'),
  );
}

// ─── pages ───
function componentPage(p) {
  const i = order.indexOf(p),
    prev = order[i - 1],
    next = order[i + 1];
  const g = groups.find((x) => x.id === p.group);
  let h = `<header class="doc-head"><h1>${p.title}</h1><p class="lede">${p.lede}</p>${p.tags ? `<div class="tags">${p.tags.map((t) => `<span class="badge">${t}</span>`).join('')}</div>` : ''}</header>`;
  // a part is shown where it lives in albedo: controls that float on the board, or inside a window.
  // a live conversation example brings its own window, so it sits on the board.
  const inWindow =
    ['inputs', 'content'].includes(p.group) ||
    (p.group === 'conversation' && !p.live);
  const home = inWindow ? 'data-home="window"' : '';
  if (p.demo)
    h += `<h2 class="sr-only">example</h2><div class="stage" ${home} ${p.stage || ''}>${p.demo}</div>`;
  if (p.body) h += p.body;
  if (p.states)
    h += `<h2>states</h2><div class="stage" ${home} data-align="start">${p.states}</div>`;
  if (p.do || p.dont)
    h += `<h2>when to use it</h2><div class="rules">${p.do ? `<div class="rule" data-kind="do"><h3>${icon('check')}use it to</h3><ul>${p.do.map((x) => `<li>${x}</li>`).join('')}</ul></div>` : ''}${p.dont ? `<div class="rule" data-kind="dont"><h3>${icon('x')}not for</h3><ul>${p.dont.map((x) => `<li>${x}</li>`).join('')}</ul></div>` : ''}</div>`;
  if (p.keys)
    h += `<h2>keyboard</h2><div class="table-wrap"><table class="table keys"><thead><tr><th scope="col">keys</th><th scope="col">what happens</th></tr></thead><tbody>${p.keys
      .map(
        ([k, v]) =>
          `<tr><td><span class="kbd-combo">${k
            .split(' ')
            .map((x) =>
              x === 'or' || x === 'then'
                ? `<span style="color:var(--muted); padding:0 4px">${x}</span>`
                : `<kbd>${x}</kbd>`,
            )
            .join('')}</span></td><td>${v}</td></tr>`,
      )
      .join('')}</tbody></table></div>`;
  if (p.a11y)
    h += `<h2>for everyone</h2><ul class="a11y-list">${p.a11y.map((x) => `<li>${icon('accessibility')}<span>${x}</span></li>`).join('')}</ul>`;
  const markup = p.demo && p.source !== false && !p.code;
  if (p.tokens || markup || p.code)
    h += `<details class="source"><summary>${icon('code')}${p.code ? 'source and tokens' : markup ? 'markup and tokens' : 'tokens'}</summary>${p.tokens ? `<div class="tokens-used" style="margin-bottom:12px">${p.tokens.map((t) => `<code>${t}</code>`).join('')}</div>` : ''}${p.code ? p.code.map(([file, text]) => codeBlock(text.trim(), { file })).join('') : markup ? codeBlock(dedent(p.sourceText || p.demo)) : ''}</details>`;
  h += `<nav class="pager" aria-label="next and previous">${prev ? `<a href="${href(prev)}" rel="prev"><span>previous</span>${prev.title}</a>` : ''}${next ? `<a href="${href(next)}" rel="next"><span>next</span>${next.title}</a>` : ''}</nav>`;
  return h;
}
// The client's components a page shows, mounted into its data-example places
// after the guide's own markup is wired, and taken down when it goes. A page's
// live entry is a component, or a component and its props.
let mounted = [];
function mountLive(el, p) {
  mounted = $$('[data-example]', el).map((target) => {
    const entry = p.live[target.dataset.example];
    const [component, props] = Array.isArray(entry) ? entry : [entry, {}];
    return mount(component, { target, props });
  });
}
let first = true;
function route() {
  const [group = 'start', id = 'home'] = location.hash.slice(2).split('/');
  const p = pages.find((x) => x.group === group && x.id === id) || pages[0];
  const el = $('#page');
  $$('.pane[data-open]').forEach((x) => x._close?.(false));
  for (const component of mounted) unmount(component);
  el.innerHTML = p.render ? p.render() : componentPage(p);
  const g = groups.find((x) => x.id === p.group);
  $('#crumbs').innerHTML =
    `<ol><li><a href="#/start/home">albedo</a></li>${p.id !== 'home' ? `<li><a href="#/start/parts">${g.title}</a></li><li><span aria-current="page">${p.title}</span></li>` : '<li><span aria-current="page">design system</span></li>'}</ol>`;
  document.title = `${p.title} · albedo design system`;
  window.lucide?.createIcons();
  enhance(el);
  mountLive(el, p);
  p.after?.(el);
  markCurrent();
  if (!first) {
    scrollTo(0, 0);
    $('#main').focus({ preventScroll: true });
  }
  first = false;
  const sheet = $('#nav-sheet');
  if (sheet.open) closeDialog(sheet);
}

// ─── search: the command palette, over every page ───
function search() {
  const d = $('#search'),
    input = $('#search-input'),
    list = $('#search-results');
  const draw = () => {
    const q = input.value.trim().toLowerCase();
    const hits = pages.filter(
      (p) =>
        !q ||
        p.title.includes(q) ||
        (p.lede || '').toLowerCase().includes(q) ||
        (p.tokens || []).some((t) => t.includes(q)),
    );
    const mark = (s) =>
      q
        ? s.replace(
            new RegExp(`(${q.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')})`, 'i'),
            '<mark>$1</mark>',
          )
        : s;
    list.innerHTML =
      groups
        .map((g) => {
          const hs = hits.filter((p) => p.group === g.id);
          return hs.length
            ? `<div role="group" aria-labelledby="sg-${g.id}" class="item-group"><div class="heading" id="sg-${g.id}" role="presentation">${g.title}</div>${hs.map((p) => `<div class="item" role="option" id="opt-${p.group}-${p.id}" data-href="${href(p)}" aria-selected="false"><i data-lucide="${g.icon}"></i><span class="body"><span class="title">${mark(p.title)}</span></span><span class="meta">${g.title}</span></div>`).join('')}</div>`
            : '';
        })
        .join('') || `<p class="none">nothing called “${esc(q)}” (・_・;)</p>`;
    window.lucide?.createIcons({ nodes: [list] });
    const firstOpt = $('[role="option"]', list);
    $$('[role="option"]', list).forEach((o) =>
      o.toggleAttribute('data-active', o === firstOpt),
    );
    firstOpt
      ? input.setAttribute('aria-activedescendant', firstOpt.id)
      : input.removeAttribute('aria-activedescendant');
  };
  const go = (o) => {
    closeDialog(d);
    location.hash = o.dataset.href.slice(1);
  };
  input.setAttribute('role', 'combobox');
  input.setAttribute('aria-expanded', 'true');
  input.setAttribute('aria-autocomplete', 'list');
  input.addEventListener('input', draw);
  input.addEventListener('keydown', (e) => {
    const opts = $$('[role="option"]', list);
    let i = opts.findIndex((o) => o.hasAttribute('data-active'));
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault();
      i = (i + (e.key === 'ArrowDown' ? 1 : -1) + opts.length) % opts.length;
      opts.forEach((o, n) => o.toggleAttribute('data-active', n === i));
      input.setAttribute('aria-activedescendant', opts[i].id);
      opts[i].scrollIntoView({ block: 'nearest' });
    } else if (e.key === 'Enter' && opts[i]) {
      e.preventDefault();
      go(opts[i]);
    }
  });
  list.addEventListener('click', (e) => {
    const o = e.target.closest('[role="option"]');
    if (o) go(o);
  });
  const open = (e) => {
    input.value = '';
    draw();
    openDialog(d, e);
    input.focus();
  };
  $('#open-search').addEventListener('click', open);
  document.addEventListener('keydown', (e) => {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      d.open ? closeDialog(d) : open(e);
    } else if (
      e.key === '/' &&
      !e.target.closest('input, textarea, [contenteditable]') &&
      !d.open
    ) {
      e.preventDefault();
      open(e);
    }
  });
}

applyCurrent();
window.lucide?.createIcons();
drawNav();
$('#nav-filter').addEventListener('input', drawNav);
$('#nav-filter').addEventListener('keydown', (e) => {
  if (e.key === 'Enter') {
    const a = $('#nav .item');
    if (a) location.hash = a.getAttribute('href').slice(1);
  }
  if (e.key === 'Escape') {
    e.target.value = '';
    drawNav();
  }
});
enhance(document.querySelector('.topbar'));
enhance($('#theme-pane'));
enhance($('#nav-sheet'));
enhance($('#search'));
// the palette wires its own listbox; take the generic combobox behaviour back off
themeControls();
search();
addEventListener('hashchange', route);
addEventListener(
  'scroll',
  () => $('#topbar').classList.toggle('scrolled', scrollY > 4),
  { passive: true },
);
route();
