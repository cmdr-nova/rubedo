// Lists what drifts from the design system on the page it runs in: controls
// still wearing the browser's look, component styles that reach the whole app,
// outlined cards, text off the type scale and content spilling out of its box.
// Paste it into the console of a dev server page; it returns the report.
(() => {
  const out = {
    uaControls: [],
    globalRules: [],
    outlinedCards: [],
    offScaleText: [],
    overflow: [],
  };
  // which component a node belongs to: its svelte hash, looked up in the dev server's per-component stylesheets
  const owner = new Map();
  for (const sh of document.styleSheets) {
    const src = (sh.ownerNode?.dataset?.viteDevId || '')
      .split('/')
      .pop()
      .split('?')[0];
    if (!src.endsWith('.svelte')) continue;
    try {
      for (const r of sh.cssRules) {
        const m = (r.selectorText || '').match(/svelte-[a-z0-9]+/);
        if (m) {
          owner.set(m[0], src);
        }
      }
    } catch {}
  }
  const file = (e) => {
    for (let n = e; n; n = n.parentElement) {
      const h = [...n.classList].find((c) => c.startsWith('svelte-'));
      if (h && owner.has(h)) return owner.get(h);
    }
    return '?';
  };
  const name = (e) =>
    '[' +
    file(e) +
    '] ' +
    e.tagName.toLowerCase() +
    [...e.classList]
      .filter((c) => !c.startsWith('svelte-'))
      .map((c) => '.' + c)
      .join('') +
    ' "' +
    (e.getAttribute('aria-label') || e.textContent || '')
      .trim()
      .replace(/\s+/g, ' ')
      .slice(0, 32) +
    '"';
  const shown = (e) => {
    const r = e.getBoundingClientRect();
    return (
      r.width > 0 && r.height > 0 && getComputedStyle(e).visibility !== 'hidden'
    );
  };
  // 1. controls still wearing the browser's own look: compare with a fresh, unstyled button
  const probe = document.createElement('button');
  probe.style.all = 'revert';
  document.body.append(probe);
  const ua = getComputedStyle(probe);
  const uaBg = ua.backgroundColor,
    uaBorder = ua.borderTopStyle + ua.borderTopColor;
  probe.remove();
  for (const b of document.querySelectorAll(
    'button, select, input:not([type=hidden])',
  )) {
    if (!shown(b)) continue;
    const cs = getComputedStyle(b);
    if (
      cs.backgroundColor === uaBg ||
      (cs.borderTopStyle + cs.borderTopColor === uaBorder &&
        cs.borderTopWidth !== '0px')
    )
      out.uaControls.push(name(b));
  }
  // 1b. buttons drawn with a stroke (the system lifts or washes buttons; only fields carry an edge)
  out.borderedControls = [];
  for (const b of document.querySelectorAll(
    'button, a[role=button], [role=button]',
  )) {
    if (!shown(b)) continue;
    const cs = getComputedStyle(b);
    const stroked =
      ['Top', 'Right', 'Bottom', 'Left'].filter(
        (s) =>
          parseFloat(cs['border' + s + 'Width']) > 0 &&
          cs['border' + s + 'Style'] !== 'none' &&
          !/rgba\(.*, 0\)$/.test(cs['border' + s + 'Color']),
      ).length === 4;
    if (stroked)
      out.borderedControls.push(
        name(b) + ' border ' + cs.borderTopWidth + ' ' + cs.borderTopStyle,
      );
  }
  // 2. component css that escaped its component: rules with no svelte hash, outside app.css
  for (const sh of document.styleSheets) {
    const src = (sh.ownerNode?.dataset?.viteDevId || sh.href || '')
      .split('/')
      .pop()
      .split('?')[0];
    if (
      !src ||
      src === 'app.css' ||
      (src.endsWith('.css') && !src.includes('svelte'))
    )
      continue;
    const walk = (rules) => {
      for (const r of rules) {
        if (r.cssRules && !r.selectorText) walk(r.cssRules);
        else if (
          r.selectorText &&
          !/svelte-/.test(r.selectorText) &&
          !/^:root|^html|^body|^\*|::backdrop/.test(r.selectorText)
        )
          out.globalRules.push(src + ': ' + r.selectorText.slice(0, 90));
      }
    };
    try {
      walk(sh.cssRules);
    } catch {}
  }
  // 3. cards drawn as outlines (the system lifts cards; it never strokes them)
  for (const e of document.querySelectorAll(
    'section, article, div, li, details',
  )) {
    if (!shown(e)) continue;
    const cs = getComputedStyle(e);
    const r = e.getBoundingClientRect();
    if (
      parseFloat(cs.borderTopWidth) > 0 &&
      cs.borderTopStyle !== 'none' &&
      parseFloat(cs.borderTopLeftRadius) >= 8 &&
      r.width > 120 &&
      r.height > 48
    )
      out.outlinedCards.push(
        name(e) + ' border ' + cs.borderTopWidth + ' ' + cs.borderTopStyle,
      );
  }
  // 4. text off the type scale (sizes are scale steps times --ui-scale or --canvas-scale)
  const root = getComputedStyle(document.documentElement);
  const ui = parseFloat(root.getPropertyValue('--ui-scale')) || 1,
    cv = parseFloat(root.getPropertyValue('--canvas-scale')) || 1;
  const steps = [10, 11, 12, 13, 14, 16, 20, 24];
  const ok = new Set(
    steps.flatMap((s) => [s, s * ui, s * cv]).map((v) => v.toFixed(1)),
  );
  const seen = new Set();
  for (const e of document.querySelectorAll('body *')) {
    if (
      !shown(e) ||
      ![...e.childNodes].some((n) => n.nodeType === 3 && n.textContent.trim())
    )
      continue;
    const fs = parseFloat(getComputedStyle(e).fontSize).toFixed(1);
    const k = fs + name(e).split(' ')[0];
    if (!ok.has(fs) && !seen.has(k)) {
      seen.add(k);
      out.offScaleText.push(fs + 'px ' + name(e));
    }
  }
  // 5. things poking out of the window or card that holds them
  for (const e of document.querySelectorAll(
    'button, .badge, span, strong, code',
  )) {
    if (!shown(e)) continue;
    const host = e.closest('article.window, .card, [class*=card], dialog');
    if (!host) continue;
    const r = e.getBoundingClientRect(),
      h = host.getBoundingClientRect();
    if (r.right > h.right + 1 || r.left < h.left - 1)
      out.overflow.push(name(e) + ' outside ' + name(host).split(' ')[0]);
  }
  for (const k in out) out[k] = [...new Set(out[k])].slice(0, 40);
  return out;
})();
