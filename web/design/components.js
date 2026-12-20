// albedo design system behaviours. Plain modules over the markup in albedo.css: every state lives in an
// ARIA attribute, so what you see is what assistive technology hears.
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const reduced = () => matchMedia('(prefers-reduced-motion: reduce)').matches;
const isRTL = (el) => getComputedStyle(el).direction === 'rtl';
let uid = 0;
const ensureId = (el, p = 'a') => el.id || (el.id = `${p}-${++uid}`);
export const keyboardOpened = (e) =>
  e && (e.detail === 0 || e.type === 'keydown');

// Place a floating pane against an anchor rect, flipping to the side with room. Sets --origin so it grows from the anchor.
export function place(
  pane,
  anchor,
  { side = 'bottom', align = 'start', gap = 6 } = {},
) {
  const a = anchor.getBoundingClientRect
    ? anchor.getBoundingClientRect()
    : anchor;
  const vw = innerWidth,
    vh = innerHeight,
    m = 8;
  pane.style.left = '0px';
  pane.style.top = '0px';
  const p = pane.getBoundingClientRect();
  const rtl = anchor.nodeType === 1 && isRTL(anchor);
  if (rtl && align !== 'center') align = align === 'start' ? 'end' : 'start';
  let top, left, oy, ox;
  if (side === 'bottom' || side === 'top') {
    const below = a.bottom + gap + p.height <= vh - m,
      above = a.top - gap - p.height >= m;
    const down = side === 'bottom' ? below || !above : !(above || !below);
    top = down ? a.bottom + gap : a.top - gap - p.height;
    oy = down ? 'top' : 'bottom';
    left =
      align === 'start'
        ? a.left
        : align === 'end'
          ? a.right - p.width
          : a.left + a.width / 2 - p.width / 2;
    ox = align === 'start' ? 'left' : align === 'end' ? 'right' : 'center';
  } else {
    const right = a.right + gap + p.width <= vw - m;
    const toRight = side === 'right' ? right : !(a.left - gap - p.width >= m);
    left = toRight ? a.right + gap : a.left - gap - p.width;
    ox = toRight ? 'left' : 'right';
    top = a.top - 4;
    oy = 'top';
  }
  left = Math.max(m, Math.min(left, vw - p.width - m));
  top = Math.max(m, Math.min(top, vh - p.height - m));
  Object.assign(pane.style, { left: `${left}px`, top: `${top}px` });
  pane.style.setProperty('--origin', `${oy} ${ox}`);
}

function showPane(pane, instant) {
  pane.toggleAttribute('data-instant', !!instant || reduced());
  pane.removeAttribute('data-closing');
  if (pane.popover) {
    if (!pane.matches(':popover-open')) pane.showPopover();
  } else pane.hidden = false;
  pane.setAttribute('data-open', '');
}
function hidePane(pane, instant) {
  if (!pane.hasAttribute('data-open')) return;
  pane.removeAttribute('data-open');
  const done = () => {
    pane.removeAttribute('data-closing');
    if (pane.popover) {
      if (pane.matches(':popover-open')) pane.hidePopover();
    } else pane.hidden = true;
  };
  if (instant || reduced() || pane.hasAttribute('data-instant')) return done();
  pane.setAttribute('data-closing', '');
  setTimeout(done, 100);
}

// Roving focus through a list of items: arrows, Home/End, and type-ahead by first letters.
function rove(
  container,
  itemSel,
  { orientation = 'vertical', wrap = true, onMove } = {},
) {
  let typed = '',
    typedAt = 0;
  container.addEventListener('keydown', (e) => {
    const items = $$(itemSel, container).filter(
      (i) =>
        !i.hidden &&
        !i.closest('[hidden]') &&
        i.getAttribute('aria-disabled') !== 'true' &&
        !i.disabled,
    );
    const i = items.indexOf(document.activeElement.closest(itemSel));
    const rtl = isRTL(container);
    const next =
      orientation === 'vertical'
        ? 'ArrowDown'
        : rtl
          ? 'ArrowLeft'
          : 'ArrowRight';
    const prev =
      orientation === 'vertical' ? 'ArrowUp' : rtl ? 'ArrowRight' : 'ArrowLeft';
    let to = null;
    if (e.key === next)
      to =
        i < 0
          ? 0
          : wrap
            ? (i + 1) % items.length
            : Math.min(i + 1, items.length - 1);
    else if (e.key === prev)
      to =
        i < 0
          ? items.length - 1
          : wrap
            ? (i - 1 + items.length) % items.length
            : Math.max(i - 1, 0);
    else if (e.key === 'Home') to = 0;
    else if (e.key === 'End') to = items.length - 1;
    else if (
      e.key.length === 1 &&
      /\S/.test(e.key) &&
      !e.metaKey &&
      !e.ctrlKey &&
      !e.altKey
    ) {
      const now = Date.now();
      typed =
        now - typedAt < 600 ? typed + e.key.toLowerCase() : e.key.toLowerCase();
      typedAt = now;
      const start = Math.max(i, 0),
        order = [
          ...items.slice(start + (typed.length === 1 ? 1 : 0)),
          ...items.slice(0, start + 1),
        ];
      const hit = order.find((it) =>
        it.textContent.trim().toLowerCase().startsWith(typed),
      );
      if (hit) to = items.indexOf(hit);
    }
    if (to == null) return;
    e.preventDefault();
    items.forEach((it, n) => (it.tabIndex = n === to ? 0 : -1));
    items[to].focus();
    onMove?.(items[to]);
  });
}

// ─── menu: dropdown, context menu, menubar ───
export function menu(trigger) {
  const pane = document.getElementById(trigger.getAttribute('aria-controls'));
  if (!pane || pane._menu) return;
  pane._menu = true;
  pane.setAttribute('popover', 'manual');
  const items = () =>
    $$('[role^="menuitem"]', pane).filter(
      (i) => i.getAttribute('aria-disabled') !== 'true',
    );
  let returnTo = trigger;
  const open = (e, at, focusLast) => {
    closeAllMenus(pane);
    returnTo = at?.returnTo || trigger;
    trigger.setAttribute('aria-expanded', 'true');
    showPane(pane, keyboardOpened(e));
    if (at?.x != null)
      place(
        pane,
        {
          left: at.x,
          right: at.x,
          top: at.y,
          bottom: at.y,
          width: 0,
          height: 0,
        },
        { gap: 2 },
      );
    else
      place(pane, trigger, {
        side: trigger.dataset.side || 'bottom',
        align: trigger.dataset.align || 'start',
      });
    const list = items();
    list.forEach((i) => (i.tabIndex = -1));
    const first = focusLast ? list.at(-1) : list[0];
    if (keyboardOpened(e) || at?.x != null) {
      first.tabIndex = 0;
      first.focus();
    } else {
      pane.tabIndex = -1;
      pane.focus({ preventScroll: true });
      if (first) first.tabIndex = 0;
    }
  };
  const close = (refocus = true) => {
    if (!pane.hasAttribute('data-open')) return;
    trigger.setAttribute('aria-expanded', 'false');
    hidePane(pane, !refocus);
    if (refocus) returnTo.focus({ preventScroll: true });
  };
  pane._close = close;
  pane._open = open;
  pane._trigger = trigger;
  $$('[role^="menuitem"] > kbd', pane).forEach((kb) => {
    kb.setAttribute('aria-hidden', 'true');
    kb.parentElement.setAttribute(
      'aria-keyshortcuts',
      kb.textContent
        .replace('⌘', 'Meta+')
        .replace('⇧', 'Shift+')
        .replace('⌥', 'Alt+'),
    );
  });
  trigger.setAttribute('aria-haspopup', 'menu');
  trigger.setAttribute('aria-expanded', 'false');
  if (!trigger.hasAttribute('data-context')) {
    trigger.addEventListener('click', (e) =>
      pane.hasAttribute('data-open') ? close() : open(e),
    );
    trigger.addEventListener('keydown', (e) => {
      if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
        e.preventDefault();
        open(e, null, e.key === 'ArrowUp');
      }
    });
  }
  rove(pane, '[role^="menuitem"]');
  pane.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      close();
    } else if (e.key === 'Tab') close(false);
    else if (
      (e.key === 'Enter' || e.key === ' ') &&
      e.target.matches('[role^="menuitem"]')
    ) {
      e.preventDefault();
      e.target.click();
    }
  });
  pane.addEventListener('click', (e) => {
    const it = e.target.closest('[role^="menuitem"]');
    if (!it || it.getAttribute('aria-disabled') === 'true') return;
    if (it.getAttribute('role') === 'menuitemcheckbox') {
      it.setAttribute(
        'aria-checked',
        it.getAttribute('aria-checked') !== 'true',
      );
      return;
    }
    if (it.getAttribute('role') === 'menuitemradio') {
      $$(
        `[role="menuitemradio"]`,
        it.closest('[role="group"]') || pane,
      ).forEach((r) => r.setAttribute('aria-checked', r === it));
    }
    pane.dispatchEvent(
      new CustomEvent('select', { detail: it, bubbles: true }),
    );
    close();
  });
}
function closeAllMenus(except) {
  $$('.pane[data-open][role="menu"]').forEach(
    (p) => p !== except && p._close?.(false),
  );
}
document.addEventListener('pointerdown', (e) => {
  $$('.pane[data-open]').forEach((p) => {
    if (
      p.contains(e.target) ||
      p._trigger?.contains(e.target) ||
      p.dataset.sticky != null
    )
      return;
    (p._close || (() => hidePane(p)))(false);
  });
});

export function contextMenu(target) {
  const pane = document.getElementById(target.dataset.contextMenu);
  const fake = Object.assign(document.createElement('button'), {
    hidden: true,
  });
  fake.setAttribute('aria-controls', pane.id);
  fake.dataset.context = '';
  target.after(fake);
  menu(fake);
  target.addEventListener('contextmenu', (e) => {
    e.preventDefault();
    pane._open(e, { x: e.clientX, y: e.clientY, returnTo: target });
  });
  target.addEventListener('keydown', (e) => {
    if (e.key === 'ContextMenu' || (e.shiftKey && e.key === 'F10')) {
      e.preventDefault();
      const r = target.getBoundingClientRect();
      pane._open(e, { x: r.left + 12, y: r.bottom - 4, returnTo: target });
    }
  });
}

export function menubar(bar) {
  const triggers = $$(':scope > button', bar);
  triggers.forEach((t, i) => {
    t.tabIndex = i ? -1 : 0;
    menu(t);
  });
  rove(bar, ':scope > button', { orientation: 'horizontal' });
  bar.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowDown' && e.target.matches('button')) {
      e.preventDefault();
      document.getElementById(e.target.getAttribute('aria-controls'))._open(e);
    }
  });
  // with a menu open, left and right move to the neighbouring menu
  triggers.forEach((t, i) => {
    const pane = document.getElementById(t.getAttribute('aria-controls'));
    pane.addEventListener('keydown', (e) => {
      if (e.key !== 'ArrowRight' && e.key !== 'ArrowLeft') return;
      e.preventDefault();
      e.stopPropagation();
      const n =
        triggers[
          (i + (e.key === 'ArrowRight' ? 1 : -1) + triggers.length) %
            triggers.length
        ];
      pane._close(false);
      n.focus();
      triggers.forEach((x) => (x.tabIndex = x === n ? 0 : -1));
      document.getElementById(n.getAttribute('aria-controls'))._open(e);
    });
    t.addEventListener('pointerenter', () => {
      if (
        triggers.some((x) => x.getAttribute('aria-expanded') === 'true') &&
        t.getAttribute('aria-expanded') !== 'true'
      ) {
        t.focus();
        document
          .getElementById(t.getAttribute('aria-controls'))
          ._open({ detail: 1 });
      }
    });
  });
}

// ─── popover: a non-modal pane of controls (model picker, date picker, filters) ───
export function popover(trigger) {
  const pane = document.getElementById(trigger.getAttribute('aria-controls'));
  if (!pane || pane._pop) return;
  pane._pop = true;
  pane.setAttribute('popover', 'manual');
  if (!pane.getAttribute('role')) pane.setAttribute('role', 'dialog');
  trigger.setAttribute('aria-expanded', 'false');
  trigger.setAttribute(
    'aria-haspopup',
    pane.getAttribute('role') === 'listbox' ? 'listbox' : 'dialog',
  );
  const open = (e) => {
    trigger.setAttribute('aria-expanded', 'true');
    showPane(pane, keyboardOpened(e));
    place(pane, trigger, {
      side: trigger.dataset.side || 'bottom',
      align: trigger.dataset.align || 'start',
    });
    const f = $(
      '[autofocus], [aria-selected="true"], input, button:not([disabled]), [tabindex="0"]',
      pane,
    );
    (f || pane).focus({ preventScroll: true });
    pane.dispatchEvent(new Event('opened'));
  };
  const close = (refocus = true) => {
    if (!pane.hasAttribute('data-open')) return;
    trigger.setAttribute('aria-expanded', 'false');
    hidePane(pane, !refocus);
    if (refocus) trigger.focus({ preventScroll: true });
  };
  pane._close = close;
  pane._open = open;
  pane._trigger = trigger;
  trigger.addEventListener('click', (e) =>
    pane.hasAttribute('data-open') ? close() : open(e),
  );
  pane.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      close();
    }
  });
  pane.addEventListener('focusout', (e) => {
    if (
      e.relatedTarget &&
      !pane.contains(e.relatedTarget) &&
      e.relatedTarget !== trigger
    )
      close(false);
  });
}

// ─── select: a button that opens a listbox of options ───
export function select(trigger) {
  const pane = document.getElementById(trigger.getAttribute('aria-controls'));
  pane.setAttribute('role', 'listbox');
  popover(trigger);
  const opts = () => $$('[role="option"]', pane);
  const label = $('.value', trigger) || trigger;
  const choose = (o) => {
    opts().forEach((x) => x.setAttribute('aria-selected', x === o));
    label.textContent =
      o.dataset.label || $('.title', o)?.textContent || o.textContent.trim();
    trigger.dispatchEvent(
      new CustomEvent('change', { detail: o.dataset.value }),
    );
    pane._close();
  };
  opts().forEach(
    (o) => (o.tabIndex = o.getAttribute('aria-selected') === 'true' ? 0 : -1),
  );
  if (!opts().some((o) => o.tabIndex === 0)) opts()[0].tabIndex = 0;
  rove(pane, '[role="option"]');
  pane.addEventListener('click', (e) => {
    const o = e.target.closest('[role="option"]');
    if (o && o.getAttribute('aria-disabled') !== 'true') choose(o);
  });
  pane.addEventListener('keydown', (e) => {
    if (
      (e.key === 'Enter' || e.key === ' ') &&
      e.target.matches('[role="option"]')
    ) {
      e.preventDefault();
      choose(e.target);
    }
  });
  trigger.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault();
      pane._open(e);
    }
  });
}

// ─── combobox: a text field that filters a listbox; focus stays in the field ───
export function combobox(input) {
  const list = document.getElementById(input.getAttribute('aria-controls'));
  list.setAttribute('popover', 'manual');
  const wrap = input.closest('.input-group') || input;
  input.setAttribute('role', 'combobox');
  input.setAttribute('aria-autocomplete', 'list');
  input.setAttribute('aria-expanded', 'false');
  let active = -1;
  const shown = () => $$('[role="option"]', list).filter((o) => !o.hidden);
  const setActive = (n) => {
    const all = shown();
    active = Math.max(-1, Math.min(n, all.length - 1));
    all.forEach((o, i) => o.toggleAttribute('data-active', i === active));
    if (active >= 0) {
      input.setAttribute('aria-activedescendant', ensureId(all[active], 'opt'));
      all[active].scrollIntoView({ block: 'nearest' });
    } else input.removeAttribute('aria-activedescendant');
  };
  const filter = () => {
    const q = input.value.trim().toLowerCase();
    $$('[role="option"]', list).forEach(
      (o) => (o.hidden = q && !o.textContent.toLowerCase().includes(q)),
    );
    $$('[role="group"]', list).forEach(
      (g) => (g.hidden = !$$('[role="option"]', g).some((o) => !o.hidden)),
    );
    const none = $('.none', list);
    if (none) none.hidden = shown().length > 0;
    setActive(q ? 0 : -1);
  };
  const open = () => {
    if (list.hasAttribute('data-open')) return;
    input.setAttribute('aria-expanded', 'true');
    list.style.minWidth = wrap.offsetWidth + 'px';
    showPane(list, true);
    place(list, wrap);
  };
  const close = () => {
    input.setAttribute('aria-expanded', 'false');
    hidePane(list, true);
    setActive(-1);
  };
  list._close = close;
  list._trigger = wrap;
  const choose = (o) => {
    $$('[role="option"]', list).forEach((x) =>
      x.setAttribute('aria-selected', x === o),
    );
    input.value =
      o.dataset.label || $('.title', o)?.textContent || o.textContent.trim();
    close();
    input.dispatchEvent(new CustomEvent('choose', { detail: o }));
  };
  input.addEventListener('input', () => {
    open();
    filter();
  });
  input.addEventListener('click', () => {
    open();
    filter();
  });
  input.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowDown') {
      e.preventDefault();
      open();
      setActive(active + 1);
    } else if (e.key === 'ArrowUp') {
      e.preventDefault();
      open();
      setActive(active < 0 ? shown().length - 1 : active - 1);
    } else if (
      e.key === 'Enter' &&
      active >= 0 &&
      list.hasAttribute('data-open')
    ) {
      e.preventDefault();
      choose(shown()[active]);
    } else if (e.key === 'Escape') {
      if (list.hasAttribute('data-open')) close();
      else input.value = '';
    } else if (e.key === 'Tab') close();
  });
  list.addEventListener('pointerdown', (e) => e.preventDefault());
  list.addEventListener('click', (e) => {
    const o = e.target.closest('[role="option"]');
    if (o) choose(o);
  });
  list.addEventListener('pointermove', (e) => {
    const o = e.target.closest('[role="option"]');
    if (o) setActive(shown().indexOf(o));
  });
}

// ─── tooltip: a short name for a control, after a pause, at once for the next one ───
let tipEl,
  tipTimer,
  tipClosedAt = 0,
  tipFor;
export function tooltips(root = document) {
  if (!tipEl) {
    tipEl = Object.assign(document.createElement('div'), {
      className: 'tooltip',
      role: 'tooltip',
      id: 'tooltip',
      hidden: true,
    });
    tipEl.setAttribute('popover', 'manual');
    document.body.append(tipEl);
    document.addEventListener(
      'keydown',
      (e) => {
        if (e.key === 'Escape' && tipFor) hideTip();
      },
      true,
    );
  }
  $$('[data-tip]', root).forEach((el) => {
    if (el._tip) return;
    el._tip = true;
    el.addEventListener('pointerenter', (e) => {
      if (e.pointerType !== 'touch') queueTip(el);
    });
    el.addEventListener('pointerleave', hideTip);
    el.addEventListener('focus', () => {
      if (el.matches(':focus-visible')) showTip(el, true);
    });
    el.addEventListener('blur', hideTip);
    el.addEventListener('pointerdown', hideTip);
  });
}
function queueTip(el) {
  clearTimeout(tipTimer);
  const warm = Date.now() - tipClosedAt < 400;
  if (warm) showTip(el, true);
  else tipTimer = setTimeout(() => showTip(el, false), 500);
}
function showTip(el, instant) {
  clearTimeout(tipTimer);
  tipFor = el;
  const text = el.dataset.tip,
    name = el.getAttribute('aria-label');
  tipEl.innerHTML = '';
  tipEl.append(text);
  if (el.dataset.tipKey) {
    const k = document.createElement('span');
    k.className = 'kbd-combo';
    el.dataset.tipKey.split(' ').forEach((x) => {
      const kb = document.createElement('kbd');
      kb.textContent = x;
      k.append(kb);
    });
    tipEl.append(k);
  }
  // a tooltip that repeats the accessible name is for eyes only; one that adds something describes the control
  if (name && name === text) tipEl.setAttribute('aria-hidden', 'true');
  else {
    tipEl.removeAttribute('aria-hidden');
    el.setAttribute('aria-describedby', 'tooltip');
  }
  tipEl.hidden = false;
  tipEl.showPopover?.();
  tipEl.toggleAttribute('data-instant', instant || reduced());
  tipEl.setAttribute('data-open', '');
  place(tipEl, el, {
    side: el.dataset.tipSide || 'top',
    align: 'center',
    gap: 6,
  });
}
function hideTip() {
  clearTimeout(tipTimer);
  if (!tipFor) return;
  tipFor.removeAttribute('aria-describedby');
  tipFor = null;
  tipClosedAt = Date.now();
  tipEl.removeAttribute('data-open');
  tipEl.hidePopover?.();
  tipEl.hidden = true;
}

// ─── hover card: a preview of what a link leads to ───
export function hoverCard(link) {
  const card = document.getElementById(link.dataset.hovercard);
  card.setAttribute('popover', 'manual');
  card._trigger = link;
  let t;
  const open = (instant) => {
    clearTimeout(t);
    t = setTimeout(
      () => {
        showPane(card, instant);
        place(card, link, { side: 'bottom', align: 'start' });
      },
      instant ? 0 : 450,
    );
  };
  const close = () => {
    clearTimeout(t);
    t = setTimeout(() => hidePane(card), 220);
  };
  card._close = () => hidePane(card, true);
  link.setAttribute('aria-describedby', card.id);
  link.addEventListener('pointerenter', () => open(false));
  link.addEventListener('pointerleave', close);
  link.addEventListener(
    'focus',
    () => link.matches(':focus-visible') && open(true),
  );
  link.addEventListener('blur', close);
  card.addEventListener('pointerenter', () => clearTimeout(t));
  card.addEventListener('pointerleave', close);
  link.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      clearTimeout(t);
      hidePane(card, true);
    }
  });
}

// ─── dialog, alert dialog, sheet, drawer ───
export function openDialog(d, e) {
  if (d.open) return;
  d.removeAttribute('data-closing');
  d.showModal();
  if (keyboardOpened(e) || reduced()) d.style.animation = 'none';
  else d.style.animation = '';
}
export function closeDialog(d, value) {
  if (!d.open || d.hasAttribute('data-closing')) return;
  if (reduced() || d.classList.contains('command')) return d.close(value);
  d.setAttribute('data-closing', '');
  setTimeout(
    () => {
      d.removeAttribute('data-closing');
      d.close(value);
    },
    d.classList.contains('drawer') ? 240 : 160,
  );
}
function dialogs(root) {
  $$('[data-open-dialog]', root).forEach((b) => {
    const d = document.getElementById(b.dataset.openDialog);
    b.setAttribute('aria-haspopup', 'dialog');
    b.addEventListener('click', (e) => openDialog(d, e));
  });
  [...(root.matches?.('dialog') ? [root] : []), ...$$('dialog', root)].forEach(
    (d) => {
      if (d._dlg) return;
      d._dlg = true;
      d.addEventListener('cancel', (e) => {
        e.preventDefault();
        closeDialog(d);
      });
      d.addEventListener('click', (e) => {
        const c = e.target.closest('[data-close]');
        if (c) {
          closeDialog(d, c.value);
          return;
        }
        // a press on the backdrop dismisses everything but an alert dialog, which wants an answer
        if (e.target === d && d.getAttribute('role') !== 'alertdialog') {
          const r = d.getBoundingClientRect();
          if (
            e.clientX < r.left ||
            e.clientX > r.right ||
            e.clientY < r.top ||
            e.clientY > r.bottom
          )
            closeDialog(d);
        }
      });
      if (d.classList.contains('drawer')) dragToDismiss(d);
    },
  );
}
// a drawer follows the finger, and a quick flick is enough to send it away
function dragToDismiss(d) {
  const grip = $('.grip', d);
  if (!grip) return;
  let y0,
    t0,
    dy = 0;
  grip.addEventListener('pointerdown', (e) => {
    y0 = e.clientY;
    t0 = performance.now();
    dy = 0;
    grip.setPointerCapture(e.pointerId);
    d.style.transition = 'none';
  });
  grip.addEventListener('pointermove', (e) => {
    if (y0 == null) return;
    dy = e.clientY - y0;
    const pull = dy < 0 ? -Math.sqrt(-dy) * 2 : dy;
    d.style.transform = `translateY(${pull}px)`;
  });
  const end = () => {
    if (y0 == null) return;
    const v = dy / (performance.now() - t0);
    y0 = null;
    d.style.transition = 'transform 300ms var(--ease-drawer)';
    if (dy > d.offsetHeight * 0.35 || v > 0.45) {
      d.style.transform = 'translateY(100%)';
      setTimeout(() => {
        d.close();
        d.style.transform = '';
        d.style.transition = '';
      }, 300);
    } else {
      d.style.transform = '';
    }
  };
  grip.addEventListener('pointerup', end);
  grip.addEventListener('pointercancel', end);
  grip.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' || e.key === ' ') {
      e.preventDefault();
      closeDialog(d);
    }
  });
}

// ─── tabs: arrows move and select; the panel follows ───
export function tabs(list) {
  const all = () => $$('[role="tab"]', list);
  const select = (t) => {
    all().forEach((x) => {
      const on = x === t;
      x.setAttribute('aria-selected', on);
      x.tabIndex = on ? 0 : -1;
      const p = document.getElementById(x.getAttribute('aria-controls'));
      if (p) p.hidden = !on;
    });
    list.dispatchEvent(new CustomEvent('change', { detail: t }));
  };
  all().forEach((t) => {
    t.tabIndex = t.getAttribute('aria-selected') === 'true' ? 0 : -1;
    t.addEventListener('click', () => select(t));
  });
  rove(list, '[role="tab"]', {
    orientation: list.getAttribute('aria-orientation') || 'horizontal',
    onMove: select,
  });
}

// ─── toggle group: one choice (radiogroup) or several (pressed buttons) ───
export function toggleGroup(g) {
  const single = g.getAttribute('role') === 'radiogroup';
  const btns = () => $$(single ? '[role="radio"]' : 'button', g);
  if (single) {
    const pick = (b) => {
      btns().forEach((x) => {
        x.setAttribute('aria-checked', x === b);
        x.tabIndex = x === b ? 0 : -1;
      });
      g.dispatchEvent(
        new CustomEvent('change', { detail: b.value || b.textContent.trim() }),
      );
    };
    btns().forEach((b) => {
      b.tabIndex = b.getAttribute('aria-checked') === 'true' ? 0 : -1;
      b.addEventListener('click', () => pick(b));
    });
    rove(g, '[role="radio"]', { orientation: 'horizontal', onMove: pick });
  } else
    btns().forEach((b) =>
      b.addEventListener('click', () =>
        b.setAttribute(
          'aria-pressed',
          b.getAttribute('aria-pressed') !== 'true',
        ),
      ),
    );
}

// ─── slider, otp ───
export function slider(s) {
  const out = s.parentElement.querySelector('output');
  const sync = () => {
    const v = ((s.value - s.min) / ((s.max || 100) - (s.min || 0))) * 100;
    s.style.setProperty('--v', v + '%');
    if (out)
      out.textContent = s.dataset.format
        ? s.dataset.format.replace('{}', s.value)
        : s.value;
  };
  s.addEventListener('input', sync);
  sync();
}
export function otp(box) {
  const input = $('input', box),
    cells = $$('.cell', box),
    n = cells.length;
  if (!input) return;
  const draw = () => {
    const v = input.value
      .replace(box.dataset.pattern === 'digits' ? /\D/g : /[^a-z0-9]/gi, '')
      .slice(0, n)
      .toLowerCase();
    if (input.value !== v) input.value = v;
    const focused = document.activeElement === input;
    cells.forEach((c, i) => {
      c.textContent = v[i] || '';
      c.toggleAttribute(
        'data-active',
        focused && i === Math.min(v.length, n - 1),
      );
    });
    if (v.length === n)
      box.dispatchEvent(new CustomEvent('complete', { detail: v }));
  };
  input.maxLength = n;
  ['input', 'focus', 'blur', 'keyup', 'click'].forEach((t) =>
    input.addEventListener(t, draw),
  );
  draw();
}

// ─── calendar: a grid of days. arrows move a day or a week, page keys a month ───
export function calendar(cal, { value = new Date(), onPick } = {}) {
  let sel = new Date(value),
    view = new Date(sel.getFullYear(), sel.getMonth(), 1),
    focusDay = new Date(sel);
  const today = new Date();
  const same = (a, b) => a.toDateString() === b.toDateString();
  const fmt = new Intl.DateTimeFormat(document.documentElement.lang || 'en', {
    month: 'long',
    year: 'numeric',
  });
  const dayName = new Intl.DateTimeFormat('en', { weekday: 'short' });
  const full = new Intl.DateTimeFormat('en', {
    weekday: 'long',
    month: 'long',
    day: 'numeric',
    year: 'numeric',
  });
  const draw = (focus) => {
    const first = new Date(view);
    const start = new Date(first);
    start.setDate(1 - ((first.getDay() + 6) % 7));
    const id = ensureId(cal, 'cal');
    cal.innerHTML = `<div class="cal-head"><button class="btn" data-variant="ghost" data-icon data-size="sm" aria-label="previous month" data-step="-1"><i data-lucide="chevron-left"></i></button><h3 id="${id}-t" aria-live="polite">${fmt.format(view)}</h3><button class="btn" data-variant="ghost" data-icon data-size="sm" aria-label="next month" data-step="1"><i data-lucide="chevron-right"></i></button></div>`;
    const t = document.createElement('table');
    t.setAttribute('role', 'grid');
    t.setAttribute('aria-labelledby', `${id}-t`);
    let h = '<thead><tr>';
    for (let i = 0; i < 7; i++) {
      const d = new Date(start);
      d.setDate(start.getDate() + i);
      h += `<th scope="col" abbr="${dayName.format(d)}">${dayName.format(d).slice(0, 2).toLowerCase()}</th>`;
    }
    h += '</tr></thead><tbody>';
    for (let w = 0; w < 6; w++) {
      h += '<tr>';
      for (let i = 0; i < 7; i++) {
        const d = new Date(start);
        d.setDate(start.getDate() + w * 7 + i);
        const past =
          d <
            new Date(today.getFullYear(), today.getMonth(), today.getDate()) &&
          cal.dataset.future != null;
        h += `<td aria-selected="${same(d, sel)}"><button type="button" data-date="${d.toISOString()}" aria-label="${full.format(d)}" tabindex="${same(d, focusDay) ? 0 : -1}" ${d.getMonth() !== view.getMonth() ? 'data-outside' : ''} ${same(d, today) ? 'data-today aria-current="date"' : ''} ${past ? 'disabled' : ''}>${d.getDate()}</button></td>`;
      }
      h += '</tr>';
    }
    t.innerHTML = h + '</tbody>';
    cal.append(t);
    window.lucide?.createIcons({ nodes: [cal] });
    if (focus) $('button[tabindex="0"]', t)?.focus();
  };
  cal.addEventListener('click', (e) => {
    const s = e.target.closest('[data-step]');
    if (s) {
      view.setMonth(view.getMonth() + +s.dataset.step);
      focusDay = new Date(view);
      draw();
      return;
    }
    const b = e.target.closest('[data-date]');
    if (b && !b.disabled) {
      sel = new Date(b.dataset.date);
      focusDay = new Date(sel);
      view = new Date(sel.getFullYear(), sel.getMonth(), 1);
      draw(true);
      onPick?.(sel);
      cal.dispatchEvent(new CustomEvent('pick', { detail: sel }));
    }
  });
  cal.addEventListener('keydown', (e) => {
    if (!e.target.matches('[data-date]')) return;
    const rtl = isRTL(cal);
    const d = new Date(focusDay);
    const m = {
      ArrowLeft: rtl ? 1 : -1,
      ArrowRight: rtl ? -1 : 1,
      ArrowUp: -7,
      ArrowDown: 7,
    }[e.key];
    if (m) d.setDate(d.getDate() + m);
    else if (e.key === 'PageUp') d.setMonth(d.getMonth() - 1);
    else if (e.key === 'PageDown') d.setMonth(d.getMonth() + 1);
    else if (e.key === 'Home') d.setDate(d.getDate() - ((d.getDay() + 6) % 7));
    else if (e.key === 'End')
      d.setDate(d.getDate() + (6 - ((d.getDay() + 6) % 7)));
    else return;
    e.preventDefault();
    focusDay = d;
    view = new Date(d.getFullYear(), d.getMonth(), 1);
    draw(true);
  });
  draw();
  return {
    get value() {
      return sel;
    },
  };
}

// ─── carousel ───
export function carousel(c) {
  const track = $('.track', c),
    slides = $$('.slide', c),
    dots = $('.dots', c);
  slides.forEach((s, i) => {
    s.setAttribute('role', 'group');
    s.setAttribute('aria-roledescription', 'slide');
    s.setAttribute('aria-label', `${i + 1} of ${slides.length}`);
  });
  if (dots)
    dots.innerHTML = slides
      .map(
        (_, i) =>
          `<button aria-label="go to picture ${i + 1}" ${i ? '' : 'aria-current="true"'}></button>`,
      )
      .join('');
  const go = (i) => {
    i = Math.max(0, Math.min(i, slides.length - 1));
    track.scrollTo({
      left: slides[i].offsetLeft - track.offsetLeft,
      behavior: reduced() ? 'auto' : 'smooth',
    });
  };
  const current = () => {
    const x = track.scrollLeft;
    let best = 0;
    slides.forEach((s, i) => {
      if (
        Math.abs(s.offsetLeft - track.offsetLeft - x) <
        Math.abs(slides[best].offsetLeft - track.offsetLeft - x)
      )
        best = i;
    });
    return best;
  };
  track.addEventListener(
    'scroll',
    () => {
      const i = current();
      $$('button', dots).forEach((b, n) =>
        n === i
          ? b.setAttribute('aria-current', 'true')
          : b.removeAttribute('aria-current'),
      );
      $('[data-prev]', c).disabled = i === 0;
      $('[data-next]', c).disabled = i === slides.length - 1;
    },
    { passive: true },
  );
  $('[data-prev]', c).addEventListener('click', () => go(current() - 1));
  $('[data-next]', c).addEventListener('click', () => go(current() + 1));
  dots?.addEventListener('click', (e) => {
    const b = e.target.closest('button');
    if (b) go($$('button', dots).indexOf(b));
  });
  track.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowRight') {
      e.preventDefault();
      go(current() + 1);
    }
    if (e.key === 'ArrowLeft') {
      e.preventDefault();
      go(current() - 1);
    }
  });
  $('[data-prev]', c).disabled = true;
}

// ─── resizable: a separator you can drag, or move with arrows ───
export function resizable(r) {
  const h = $('.resize-handle', r),
    a = h.previousElementSibling,
    vertical = r.getAttribute('aria-orientation') === 'vertical';
  const set = (v) => {
    v = Math.max(
      +h.getAttribute('aria-valuemin'),
      Math.min(+h.getAttribute('aria-valuemax'), v),
    );
    a.style.flex = `0 0 ${v}%`;
    h.setAttribute('aria-valuenow', Math.round(v));
  };
  set(+h.getAttribute('aria-valuenow') || 50);
  h.addEventListener('pointerdown', (e) => {
    h.setPointerCapture(e.pointerId);
    h.setAttribute('data-dragging', '');
    const rect = r.getBoundingClientRect(),
      rtl = isRTL(r);
    const move = (ev) =>
      set(
        vertical
          ? ((ev.clientY - rect.top) / rect.height) * 100
          : ((rtl ? rect.right - ev.clientX : ev.clientX - rect.left) /
              rect.width) *
              100,
      );
    const up = () => {
      h.removeAttribute('data-dragging');
      h.removeEventListener('pointermove', move);
    };
    h.addEventListener('pointermove', move);
    h.addEventListener('pointerup', up, { once: true });
  });
  h.addEventListener('keydown', (e) => {
    const now = +h.getAttribute('aria-valuenow'),
      step = e.shiftKey ? 10 : 2,
      rtl = isRTL(r);
    const dir = {
      ArrowLeft: rtl ? 1 : -1,
      ArrowRight: rtl ? -1 : 1,
      ArrowUp: -1,
      ArrowDown: 1,
    }[e.key];
    if (dir && vertical === (e.key === 'ArrowUp' || e.key === 'ArrowDown')) {
      e.preventDefault();
      set(now + dir * step);
    } else if (e.key === 'Home') {
      e.preventDefault();
      set(+h.getAttribute('aria-valuemin'));
    } else if (e.key === 'End') {
      e.preventDefault();
      set(+h.getAttribute('aria-valuemax'));
    } else if (e.key === 'Enter') {
      e.preventDefault();
      set(
        now <= +h.getAttribute('aria-valuemin')
          ? 50
          : +h.getAttribute('aria-valuemin'),
      );
    }
  });
}

// ─── data table: sort, select, filter, page ───
export function dataTable(box) {
  const table = $('table', box),
    body = $('tbody', table),
    all = $('thead .check', table),
    count = $('[data-count]', box),
    filter = $('[data-filter]', box);
  const rows = () => $$('tr', body);
  const sync = () => {
    const r = rows().filter((x) => !x.hidden),
      on = r.filter((x) => $('.check', x).checked);
    r.forEach((x) => x.setAttribute('aria-selected', $('.check', x).checked));
    all.checked = on.length && on.length === r.length;
    all.indeterminate = on.length > 0 && on.length < r.length;
    if (count)
      count.textContent = on.length
        ? `${on.length} of ${r.length} selected`
        : `${r.length} sessions`;
    const bulk = $('[data-bulk]', box);
    if (bulk) bulk.hidden = !on.length;
  };
  all.addEventListener('change', () => {
    rows()
      .filter((x) => !x.hidden)
      .forEach((x) => ($('.check', x).checked = all.checked));
    sync();
  });
  body.addEventListener('change', sync);
  $$('th .sort', table).forEach((b) =>
    b.addEventListener('click', () => {
      const th = b.closest('th'),
        i = [...th.parentElement.children].indexOf(th),
        dir =
          th.getAttribute('aria-sort') === 'ascending'
            ? 'descending'
            : 'ascending';
      $$('th', table).forEach((x) => x.removeAttribute('aria-sort'));
      th.setAttribute('aria-sort', dir);
      const key = (tr) => {
        const c = tr.children[i];
        return c.dataset.sort ?? c.textContent.trim();
      };
      rows()
        .sort((x, y) => {
          const a = key(x),
            b2 = key(y),
            n = parseFloat(a) - parseFloat(b2);
          return (
            (isNaN(n) ? a.localeCompare(b2) : n) *
            (dir === 'ascending' ? 1 : -1)
          );
        })
        .forEach((tr) => body.append(tr));
      const live = $('[data-live]', box);
      if (live) live.textContent = `sorted by ${b.textContent.trim()}, ${dir}`;
    }),
  );
  filter?.addEventListener('input', () => {
    const q = filter.value.toLowerCase();
    rows().forEach(
      (r) => (r.hidden = q && !r.textContent.toLowerCase().includes(q)),
    );
    sync();
  });
  sync();
}

// ─── toast: polite news that leaves by itself, and stays while you read it ───
let toaster;
export function toast({
  title,
  desc = '',
  tone = 'neutral',
  action,
  icon,
  duration = 5000,
} = {}) {
  if (!toaster) {
    toaster = Object.assign(document.createElement('section'), {
      className: 'toaster',
    });
    toaster.setAttribute('aria-label', 'notifications');
    toaster.setAttribute('popover', 'manual');
    document.body.append(toaster);
  }
  toaster.showPopover?.();
  const t = document.createElement('div');
  t.className = 'toast';
  t.dataset.tone = tone;
  t.setAttribute('role', tone === 'danger' ? 'alert' : 'status');
  const ic =
    icon ||
    { success: 'circle-check', danger: 'circle-alert', neutral: 'info' }[
      tone
    ] ||
    'info';
  t.innerHTML = `<i data-lucide="${ic}"></i><div class="body"><div class="title"></div>${desc ? '<div class="desc"></div>' : ''}</div>${action ? '<button class="btn" data-size="sm"></button>' : ''}<button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="dismiss"><i data-lucide="x"></i></button>`;
  $('.title', t).textContent = title;
  if (desc) $('.desc', t).textContent = desc;
  toaster.append(t);
  window.lucide?.createIcons({ nodes: [t] });
  let left = duration,
    started = Date.now(),
    timer;
  const leave = () => {
    t.setAttribute('data-leaving', '');
    setTimeout(() => t.remove(), 260);
  };
  const run = () => {
    started = Date.now();
    timer = setTimeout(leave, left);
  };
  const pause = () => {
    clearTimeout(timer);
    left -= Date.now() - started;
  };
  if (action) {
    const b = $('.body + .btn', t);
    b.textContent = action.label;
    b.addEventListener('click', () => {
      action.run?.();
      leave();
    });
  }
  $('[aria-label="dismiss"]', t).addEventListener('click', leave);
  t.addEventListener('pointerenter', pause);
  t.addEventListener('pointerleave', run);
  t.addEventListener('focusin', pause);
  t.addEventListener('focusout', run);
  document.addEventListener('visibilitychange', () =>
    document.hidden ? pause() : run(),
  );
  // a swipe toward the edge dismisses
  let x0;
  t.addEventListener('pointerdown', (e) => {
    if (e.target.closest('button')) return;
    x0 = e.clientX;
    t.setPointerCapture(e.pointerId);
    t.style.transition = 'none';
  });
  t.addEventListener('pointermove', (e) => {
    if (x0 == null) return;
    const dx = Math.max(0, e.clientX - x0);
    t.style.transform = `translateX(${dx}px)`;
    t.style.opacity = 1 - dx / 300;
  });
  t.addEventListener('pointerup', (e) => {
    if (x0 == null) return;
    const dx = e.clientX - x0;
    x0 = null;
    t.style.transition = '';
    if (dx > 80) leave();
    else {
      t.style.transform = '';
      t.style.opacity = '';
    }
  });
  run();
  return t;
}

// ─── message scroller: follow the end; once you scroll up, new words wait behind a button ───
export function scroller(s) {
  const log = $('.log', s),
    pill = $('.latest', s);
  let pinned = true,
    unseen = 0;
  const atEnd = () => log.scrollHeight - log.scrollTop - log.clientHeight < 24;
  const toEnd = (smooth) =>
    log.scrollTo({
      top: log.scrollHeight,
      behavior: smooth && !reduced() ? 'smooth' : 'auto',
    });
  log.addEventListener(
    'scroll',
    () => {
      pinned = atEnd();
      if (pinned) {
        unseen = 0;
        pill.removeAttribute('data-shown');
      }
    },
    { passive: true },
  );
  pill.addEventListener('click', () => {
    toEnd(true);
    log.focus({ preventScroll: true });
  });
  new MutationObserver(() => {
    if (pinned) toEnd(false);
    else {
      unseen++;
      pill.setAttribute('data-shown', '');
      const n = $('.n', pill);
      if (n) n.textContent = unseen === 1 ? 'new reply' : 'new replies';
    }
  }).observe(log, { childList: true, subtree: true, characterData: true });
  toEnd(false);
  return { toEnd };
}

// ─── disclosure: a trace, a tool step, anything that folds ───
function disclosures(root) {
  $$('[data-disclosure]', root).forEach((b) => {
    if (b._disc) return;
    b._disc = true;
    b.addEventListener('click', () => {
      const on = b.getAttribute('aria-expanded') !== 'true';
      b.setAttribute('aria-expanded', on);
      const p = document.getElementById(b.getAttribute('aria-controls'));
      if (p) p.hidden = !on;
    });
  });
}

// ─── code block: copy says it worked where you looked; wrap is a toggle; long code folds ───
function codeBlocks(root) {
  $$('.code-block', root).forEach((cb) => {
    if (cb._cb) return;
    cb._cb = true;
    const copy = $('[data-copy]', cb),
      wrap = $('[data-wrap-toggle]', cb),
      more = $('.more .btn', cb),
      pre = $('pre', cb);
    const reach = () => {
      const scrolls =
        pre.scrollWidth > pre.clientWidth + 1 && !cb.hasAttribute('data-wrap');
      pre.tabIndex = scrolls ? 0 : -1;
      if (scrolls)
        pre.setAttribute('aria-label', $('.file', cb)?.textContent || 'code');
      else pre.removeAttribute('tabindex');
    };
    requestAnimationFrame(reach);
    new ResizeObserver(reach).observe(pre);
    copy?.addEventListener('click', async () => {
      const text = $$('.ln', cb)
        .filter((l) => l.dataset.diff !== '-')
        .map((l) =>
          l.textContent.replace(/^[+\- ]/, l.dataset.diff ? '' : '$&'),
        )
        .join('\n');
      try {
        await navigator.clipboard.writeText(text);
      } catch {}
      const label = copy.getAttribute('aria-label');
      copy.innerHTML = '<i data-lucide="check"></i>';
      copy.setAttribute('aria-label', 'copied');
      window.lucide?.createIcons({ nodes: [copy] });
      const live = $('.sr-live', cb);
      if (live) live.textContent = 'copied';
      setTimeout(() => {
        copy.innerHTML = '<i data-lucide="copy"></i>';
        copy.setAttribute('aria-label', label);
        window.lucide?.createIcons({ nodes: [copy] });
        if (live) live.textContent = '';
      }, 1600);
    });
    wrap?.addEventListener('click', () => {
      const on = wrap.getAttribute('aria-pressed') !== 'true';
      wrap.setAttribute('aria-pressed', on);
      cb.toggleAttribute('data-wrap', on);
      reach();
    });
    more?.addEventListener('click', () => {
      const clipped = cb.toggleAttribute('data-clipped');
      more.textContent = clipped ? more.dataset.more : 'show less';
      more.setAttribute('aria-expanded', !clipped);
    });
  });
}

// ─── questionnaire: number keys pick, enter answers, skip is always there ───
export function questionnaire(q) {
  const form = q.matches('form') ? q : $('form', q);
  form.addEventListener('keydown', (e) => {
    if (e.target.matches('textarea, input[type="text"]')) return;
    const n = parseInt(e.key, 10);
    if (!n) return;
    const opts = $$('input[type="radio"], input[type="checkbox"]', form);
    const o = opts[n - 1];
    if (!o) return;
    e.preventDefault();
    o.click();
    o.focus();
  });
  // typing in "something else" picks it
  $$('.choice[data-custom] .input', form).forEach((field) =>
    field.addEventListener('input', () => {
      $('.radio', field.closest('.choice')).checked = true;
    }),
  );
  form.addEventListener('submit', (e) => {
    e.preventDefault();
    const picked = $$('input:checked', form).map((i) => {
      const choice = i.closest('.choice');
      return (
        $('.title', choice)?.textContent ||
        $('.input', choice)?.value ||
        'something else'
      );
    });
    if (!picked.length) return;
    const done = document.createElement('div');
    done.className = 'answered';
    done.setAttribute('role', 'status');
    done.innerHTML =
      '<i data-lucide="check"></i><span>you answered <b></b></span><button class="btn" data-variant="ghost" data-size="sm" type="button">change</button>';
    $('b', done).textContent = picked.join(', ');
    const holder = q.closest('[data-q-holder]') || q;
    const keep = holder.innerHTML;
    holder.replaceChildren(done);
    window.lucide?.createIcons({ nodes: [done] });
    $('button', done).addEventListener('click', () => {
      holder.innerHTML = keep;
      window.lucide?.createIcons({ nodes: [holder] });
      questionnaire($('.questionnaire', holder) || holder);
      $('input:checked, input', holder)?.focus();
    });
    $('button', done).focus();
  });
}

// ─── composer: enter sends, shift+enter breaks the line, the send button turns to stop while albedo works ───
export function composer(c, { onSend } = {}) {
  const ta = $('textarea', c),
    send = $('.send', c);
  // send fills once there is something to send, and stays filled as stop
  const sync = () => {
    send.toggleAttribute(
      'data-filled',
      c.hasAttribute('data-running') ||
        !!ta.value.trim() ||
        !!$('.attachment', c),
    );
  };
  const setRunning = (on) => {
    c.toggleAttribute('data-running', on);
    send.setAttribute('aria-label', on ? 'stop' : 'send');
    send.dataset.tip = on ? 'stop' : 'send';
    send.innerHTML = on
      ? '<i data-lucide="square"></i>'
      : '<i data-lucide="arrow-up"></i>';
    window.lucide?.createIcons({ nodes: [send] });
    sync();
  };
  const go = () => {
    if (c.hasAttribute('data-running')) {
      setRunning(false);
      return;
    }
    const text = ta.value.trim();
    if (!text) return;
    ta.value = '';
    sync();
    onSend?.(text, { setRunning });
    ta.focus();
  };
  ta.addEventListener('input', sync);
  ta.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      go();
    }
  });
  send.addEventListener('click', go);
  c.addEventListener('click', (e) => {
    const x = e.target.closest('.attachment [data-remove]');
    if (x) {
      const a = x.closest('.attachment');
      const name = $('.name', a)?.textContent;
      a.remove();
      sync();
      ta.focus();
      toast({
        title: `removed ${name}`,
        tone: 'neutral',
        icon: 'paperclip',
        duration: 3000,
      });
    }
  });
  c.addEventListener('dragover', (e) => {
    e.preventDefault();
    c.setAttribute('data-over', '');
  });
  c.addEventListener('dragleave', (e) => {
    if (!c.contains(e.relatedTarget)) c.removeAttribute('data-over');
  });
  c.addEventListener('drop', (e) => {
    e.preventDefault();
    c.removeAttribute('data-over');
  });
  sync();
  return { setRunning };
}

// ─── marker: a pin points at its note; the passage lights while you look at either ───
function markers(root) {
  $$('.pin[data-note]', root).forEach((pin) => {
    if (pin._pin) return;
    pin._pin = true;
    const note = document.getElementById(pin.dataset.note),
      mark = pin.previousElementSibling?.matches('.marker')
        ? pin.previousElementSibling
        : null;
    const lit = (on) => {
      mark?.toggleAttribute('data-active', on);
      note?.toggleAttribute('data-active', on);
    };
    pin.setAttribute('aria-describedby', note.id);
    ['pointerenter', 'focus'].forEach((t) =>
      pin.addEventListener(t, () => lit(true)),
    );
    ['pointerleave', 'blur'].forEach((t) =>
      pin.addEventListener(t, () => lit(false)),
    );
    pin.addEventListener('click', () => {
      note.scrollIntoView({
        block: 'nearest',
        behavior: reduced() ? 'auto' : 'smooth',
      });
      note.focus();
    });
    note.addEventListener('pointerenter', () => lit(true));
    note.addEventListener('pointerleave', () => lit(false));
  });
}

// ─── live face: albedo at work steps through frames on one clock; still under reduced motion ───
const faces = new Set();
let faceTick;
function liveFaces(root) {
  $$('.face-live', root).forEach((f) => faces.add(f));
  if (faceTick || reduced()) return;
  faceTick = setInterval(
    () =>
      faces.forEach((f) => {
        if (!f.isConnected) return faces.delete(f);
        const fr = [...f.children];
        const i = fr.findIndex((x) => x.hasAttribute('data-on'));
        fr.forEach((x, n) =>
          x.toggleAttribute('data-on', n === (i + 1) % fr.length),
        );
      }),
    500,
  );
}

// ─── navigation menu: disclosure buttons that open panels of links ───
function navMenus(root) {
  $$('.nav-menu', root).forEach((nav) => {
    const triggers = $$('button.trigger', nav);
    triggers.forEach((t) => {
      const panel = document.getElementById(t.getAttribute('aria-controls'));
      panel.setAttribute('popover', 'manual');
      panel._trigger = t;
      panel._close = (refocus) => {
        t.setAttribute('aria-expanded', 'false');
        hidePane(panel, true);
        if (refocus) t.focus();
      };
      const open = (e) => {
        triggers.forEach(
          (o) =>
            o !== t &&
            document.getElementById(o.getAttribute('aria-controls'))._close(),
        );
        t.setAttribute('aria-expanded', 'true');
        showPane(panel, keyboardOpened(e));
        place(panel, t, { align: 'start' });
      };
      t.addEventListener('click', (e) =>
        t.getAttribute('aria-expanded') === 'true' ? panel._close() : open(e),
      );
      panel.addEventListener('keydown', (e) => {
        if (e.key === 'Escape') panel._close(true);
      });
      t.addEventListener('keydown', (e) => {
        if (e.key === 'Escape') panel._close();
      });
      panel.addEventListener('focusout', (e) => {
        if (
          e.relatedTarget &&
          !panel.contains(e.relatedTarget) &&
          e.relatedTarget !== t
        )
          panel._close();
      });
    });
  });
}

// ─── chart: bars you can point at or tab through; the readout speaks the value ───
function charts(root) {
  $$('.chart[data-bars]', root).forEach((ch) => {
    const out = $('.readout', ch);
    const show = (b) => {
      out.innerHTML = b
        ? `<b>${b.dataset.label}</b> · ${b.dataset.value}`
        : out.dataset.idle;
    };
    out.dataset.idle = out.innerHTML;
    $$('.bar', ch).forEach((b) => {
      ['pointerenter', 'focus'].forEach((t) =>
        b.addEventListener(t, () => show(b)),
      );
      ['pointerleave', 'blur'].forEach((t) =>
        b.addEventListener(t, () => show(null)),
      );
    });
  });
}

// ─── sidebar ───
function sidebars(root) {
  $$('[data-collapse-sidebar]', root).forEach((b) =>
    b.addEventListener('click', () => {
      const sb = document.getElementById(b.getAttribute('aria-controls'));
      const collapsed = sb.toggleAttribute('data-collapsed');
      b.setAttribute('aria-expanded', !collapsed);
      b.setAttribute('aria-label', collapsed ? 'show sidebar' : 'hide sidebar');
      b.dataset.tip = b.getAttribute('aria-label');
    }),
  );
  $$('.sidebar nav', root).forEach((nav) =>
    nav.addEventListener('click', (e) => {
      const it = e.target.closest('.item[href], .item[data-nav]');
      if (!it) return;
      e.preventDefault();
      $$('.item', nav).forEach((x) => x.removeAttribute('aria-current'));
      it.setAttribute('aria-current', 'page');
    }),
  );
}

// A box that scrolls must be reachable from the keyboard, but only while it actually scrolls.
function scrollables(root) {
  $$('.table-wrap, .pane-part, .scroll-area', root).forEach((box) => {
    if (box._scr) return;
    box._scr = true;
    const authored = box.hasAttribute('tabindex');
    const sync = () => {
      if (authored) return;
      const scrolls =
        box.scrollWidth > box.clientWidth + 1 ||
        box.scrollHeight > box.clientHeight + 1;
      if (scrolls) {
        box.tabIndex = 0;
        if (!box.getAttribute('role')) box.setAttribute('role', 'region');
        if (!box.hasAttribute('aria-label'))
          box.setAttribute(
            'aria-label',
            box.querySelector('caption, h2, h3, b')?.textContent.trim() ||
              'scrolling content',
          );
      } else box.removeAttribute('tabindex');
    };
    requestAnimationFrame(sync);
    new ResizeObserver(sync).observe(box);
  });
}

// Wire every component found under root. Safe to call again on new markup.
export function enhance(root = document) {
  $$('[aria-haspopup="menu"][aria-controls], [data-menu]', root).forEach(
    (t) => !t.closest('.menubar') && menu(t),
  );
  $$('.menubar', root).forEach(menubar);
  $$('[data-context-menu]', root).forEach(contextMenu);
  $$('[data-popover]', root).forEach(popover);
  $$('[data-select]', root).forEach(select);
  $$('input[data-combobox]', root).forEach(combobox);
  $$('[data-hovercard]', root).forEach(hoverCard);
  $$('[role="tablist"]', root).forEach(tabs);
  $$('[data-toggle-group]', root).forEach(toggleGroup);
  $$('input.slider', root).forEach(slider);
  $$('.otp', root).forEach(otp);
  $$('.carousel', root).forEach(carousel);
  $$('.resizable', root).forEach(resizable);
  $$('[data-table]', root).forEach(dataTable);
  $$('.scroller', root).forEach((s) => s._sc || (s._sc = scroller(s)));
  $$('.questionnaire', root).forEach(questionnaire);
  dialogs(root);
  disclosures(root);
  codeBlocks(root);
  scrollables(root);
  markers(root);
  liveFaces(root);
  navMenus(root);
  charts(root);
  sidebars(root);
  tooltips(root);
}
export { $, $$, rove };
