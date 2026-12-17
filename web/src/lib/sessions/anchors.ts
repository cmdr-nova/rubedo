import { pageHosts, type PageHost } from '../runtime/artifacts.svelte';
import { slotOf, type Target } from '../board/board.svelte';
import { locate, quoteAt, tidy } from '../ui/quote';
import { parseDiff } from '../transcript/review';
import { selection } from '../runtime/tie.svelte';

// Where a note's target is on screen, and what is under a point when a note
// is dropped. Targets are found in the DOM by what they show, so a tie
// survives the window redrawing: a window by its node id, a chat message or
// step by `data-entry`, a passage of text by its words inside the entry it
// was in, diff lines by the diff's `data-diff` key and the line's number
// inside Pierre's shadow root. An artifact's page is another document, so it
// is asked instead: what is under a point, and where the parts and passages
// notes are tied to are, through its bridge.

/** Diffs on screen by key, so a dropped note can quote the lines it lands on. */
export const diffs = new Map<
  string,
  { path: string; change: number; diff: string }
>();

export function diffKey(window: string, path: string, change: number) {
  return `${window}#${path}#${change}`;
}

type TextTarget = Extract<Target, { kind: 'text' }>;
type PassageTarget = Extract<Target, { kind: 'passage' }>;

function windowOf(element: Element | null): string | null {
  const slot = element?.closest<HTMLElement>('.window-slot');
  return slot && slot.dataset.type !== 'note'
    ? (slot.dataset.id ?? null)
    : null;
}

function windowNode(window: string): Element | null {
  return slotOf(window);
}

/** The blocks of a message a dropped note picks out: what reads as one paragraph, item, code block or row. */
const BLOCKS = 'p, li, pre, h1, h2, h3, h4, h5, h6, tr, blockquote, dt, dd';

function union(rects: DOMRect[]): DOMRect | null {
  if (!rects.length) return null;
  const left = Math.min(...rects.map((rect) => rect.left));
  const top = Math.min(...rects.map((rect) => rect.top));
  return new DOMRect(
    left,
    top,
    Math.max(...rects.map((rect) => rect.right)) - left,
    Math.max(...rects.map((rect) => rect.bottom)) - top,
  );
}

export function intersect(rect: DOMRect, frame: DOMRect): DOMRect | null {
  const top = Math.max(rect.top, frame.top);
  const bottom = Math.min(rect.bottom, frame.bottom);
  const left = Math.max(rect.left, frame.left);
  const right = Math.min(rect.right, frame.right);
  return bottom > top && right > left
    ? new DOMRect(left, top, right - left, bottom - top)
    : null;
}

/** What scrolls `element`, if anything does. */
function scrollerOf(element: Element): HTMLElement | null {
  const root = element.getRootNode();
  return (
    root instanceof ShadowRoot ? root.host : element
  ).closest<HTMLElement>('.nowheel');
}

/** What a target's on-screen box is held inside: whatever scrolls it, else its window. */
function frameOf(element: Element): DOMRect | undefined {
  const root = element.getRootNode();
  const light = root instanceof ShadowRoot ? root.host : element;
  return (
    scrollerOf(element) ?? light.closest('.window-slot')
  )?.getBoundingClientRect();
}

/**
 * Scrolls whatever scrolls `target` to show it, a third of the way down. A
 * view that draws only the rows near its scroll position (the chat) takes a
 * cancelable `reveal` event from the anchor, brings its row in and settles,
 * then calls the event's `detail` to finish the scroll.
 */
export function showTarget(target: Target) {
  const anchor = anchorOf(target);
  const view = anchor && scrollerOf(anchor);
  if (!anchor || !view) return;
  const show = () =>
    scrollToShow(
      view,
      (target.kind === 'text' && textRange(target)?.getBoundingClientRect()) ||
        anchor.getBoundingClientRect(),
    );
  const reveal = new CustomEvent('reveal', {
    bubbles: true,
    cancelable: true,
    detail: show,
  });
  if (anchor.dispatchEvent(reveal)) show();
}

/** Scrolls `view` to show what is at `rect` on screen a third of the way down; a canvas may scale it, and scrolling counts unscaled pixels. */
export function scrollToShow(view: HTMLElement, rect: DOMRect) {
  const box = view.getBoundingClientRect();
  const scale = box.height / view.clientHeight || 1;
  const top =
    view.scrollTop + (rect.top - box.top) / scale - view.clientHeight / 3;
  view.scrollTo({
    top,
    behavior: matchMedia('(prefers-reduced-motion: reduce)').matches
      ? 'auto'
      : 'smooth',
  });
}

/** Where a passage was found: the entry it was in, else its whole window. */
function scopeOf(target: TextTarget): Element | null {
  const node = windowNode(target.window);
  return (
    (target.entry
      ? node?.querySelector(`[data-entry="${CSS.escape(target.entry)}"]`)
      : null) ?? node
  );
}

/** A range over a stretch of a scope's text, by offsets into its `textContent`. */
function rangeAt(scope: Node, start: number, end: number): Range | null {
  const walker = document.createTreeWalker(scope, NodeFilter.SHOW_TEXT);
  const range = document.createRange();
  let seen = 0;
  let begun = false;
  for (
    let node = walker.nextNode() as Text | null;
    node;
    node = walker.nextNode() as Text | null
  ) {
    const next = seen + node.data.length;
    if (!begun && start < next) {
      range.setStart(node, start - seen);
      begun = true;
    }
    if (begun && end <= next) {
      range.setEnd(node, end - seen);
      return range;
    }
    seen = next;
  }
  return null;
}

/** How far into a scope's text a point in it is. */
function offsetIn(scope: Node, container: Node, offset: number): number {
  const before = document.createRange();
  before.setStart(scope, 0);
  before.setEnd(container, offset);
  return before.toString().length;
}

/** Most passages kept: a range holds its text nodes alive, so the rest are let go, least recently used first. */
const KEPT = 300;

/** Ranges already found, kept while their text is still there. */
const found = new Map<string, Range>();

/** Passages not found, with the scope searched and a watch on it: not searched again until its text changes. */
const missed = new Map<
  string,
  { scope: Element; watch: MutationObserver; changed: boolean }
>();

const keys = new WeakMap<TextTarget, string>();

function keyOf(target: TextTarget) {
  let key = keys.get(target);
  if (key === undefined)
    keys.set(
      target,
      (key = JSON.stringify([
        target.window,
        target.entry,
        target.prefix,
        target.quote,
        target.suffix,
      ])),
    );
  return key;
}

function forget(key: string) {
  found.delete(key);
  missed.get(key)?.watch.disconnect();
  missed.delete(key);
}

/** Drops what was kept for passages no note is tied to any more. */
export function forgetTexts(live: TextTarget[]) {
  const keep = new Set(live.map(keyOf));
  for (const key of [...found.keys(), ...missed.keys()])
    if (!keep.has(key)) forget(key);
}

/** What one frame has already looked up; null outside `measuring`, where nothing is reused. */
let drawing: {
  anchors: Map<string, Element | null>;
  ranges: Map<TextTarget, Range | null>;
} | null = null;

/** Starts reusing lookups for one frame of drawing, until the function it returns is called. */
export function measuring(): () => void {
  drawing = { anchors: new Map(), ranges: new Map() };
  return () => {
    drawing = null;
  };
}

/** The range a passage covers now, found again by its words when the window has redrawn. */
export function textRange(target: TextTarget): Range | null {
  if (drawing?.ranges.has(target)) return drawing.ranges.get(target)!;
  const range = findRange(target);
  drawing?.ranges.set(target, range);
  return range;
}

function findRange(target: TextTarget): Range | null {
  const key = keyOf(target);
  const known = found.get(key);
  if (
    known?.startContainer.isConnected &&
    known.endContainer.isConnected &&
    known.toString() === target.quote
  ) {
    found.delete(key);
    found.set(key, known);
    return known;
  }
  const scope = scopeOf(target);
  const miss = missed.get(key);
  if (
    miss &&
    miss.scope === scope &&
    !miss.changed &&
    !miss.watch.takeRecords().length
  )
    return null;
  forget(key);
  const at = scope && locate(scope.textContent ?? '', target);
  const range = at ? rangeAt(scope!, at.start, at.end) : null;
  if (range) {
    found.set(key, range);
    if (found.size > KEPT) forget(found.keys().next().value!);
  } else if (scope) {
    const entry = {
      scope,
      changed: false,
      watch: new MutationObserver(() => (entry.changed = true)),
    };
    entry.watch.observe(scope, {
      subtree: true,
      childList: true,
      characterData: true,
    });
    missed.set(key, entry);
    if (missed.size > KEPT) forget(missed.keys().next().value!);
  }
  return range;
}

/** A passage of a window's own text as a note's target: a selection, or a block of a message. */
export function textTarget(range: Range): Target | undefined {
  const element = (node: Node) =>
    node instanceof Element ? node : node.parentElement;
  const start = element(range.startContainer);
  const window = windowOf(start);
  if (
    !window ||
    windowOf(element(range.endContainer)) !== window ||
    document.activeElement?.matches('textarea, input') ||
    start?.closest(
      'textarea, input, button, .context-picker, .picker, [contenteditable]',
    )
  )
    return undefined;
  const entry = element(range.commonAncestorContainer)?.closest<HTMLElement>(
    '[data-entry]',
  );
  const scope = entry ?? windowNode(window);
  if (!scope) return undefined;
  const from = offsetIn(scope, range.startContainer, range.startOffset);
  const passage = quoteAt(
    scope.textContent ?? '',
    from,
    from + range.toString().length,
  );
  return passage.quote.trim()
    ? { kind: 'text', window, entry: entry?.dataset.entry, ...passage }
    : undefined;
}

/** Where the selected text is on screen, line by line. */
export function selectionLines(): DOMRect[] {
  const current = selection.current;
  if (!current) return [];
  if (current.range) return rangeLines(current.range);
  const frame = current.page.frameBox()?.rect;
  return frame
    ? current.lines.flatMap(
        (line) => intersect(current.page.onScreen(line) ?? frame, frame) ?? [],
      )
    : [];
}

const QUOTE_CHARS = 600;

function excerpt(text: string) {
  const trimmed = text.replace(/\s+\n/g, '\n').trim();
  return trimmed.length > QUOTE_CHARS
    ? `${trimmed.slice(0, QUOTE_CHARS)}…`
    : trimmed;
}

/** The lines of a diff a note covers, as diff text with their signs. */
export function quoteLines(
  diff: string,
  side: 'additions' | 'deletions',
  start: number,
  end: number,
): string {
  return parseDiff(diff)
    .flatMap((line) => {
      if (line.kind === 'hunk') return [];
      const number = side === 'additions' ? line.new : line.old;
      if (number === null || number < start || number > end) return [];
      return [
        (line.kind === 'add' ? '+' : line.kind === 'remove' ? '-' : ' ') +
          line.text,
      ];
    })
    .join('\n');
}

/** What a note dropped at a point on screen would be about, and where that is on screen. */
export function pick(
  x: number,
  y: number,
): { target: Target; rect: DOMRect } | undefined {
  // Text the person selected is what they mean, wherever it is.
  const chosen = selection.current;
  const lines = chosen ? selectionLines() : [];
  if (
    chosen &&
    lines.some(
      (line) =>
        x >= line.left - 4 &&
        x <= line.right + 4 &&
        y >= line.top - 2 &&
        y <= line.bottom + 2,
    )
  )
    return { target: chosen.target, rect: union(lines)! };

  const hit = document
    .elementsFromPoint(x, y)
    .find((element) => !element.closest('.window-slot[data-type="note"]'));
  if (!hit) return undefined;
  const window = windowOf(hit);
  if (!window) return undefined;

  const page = pageHosts.get(window);
  const part = page && pagePart(window, page, x, y);
  if (part) return part;

  if (hit.tagName.toLowerCase() === 'diffs-container' && hit.shadowRoot) {
    const row = (hit.shadowRoot.elementsFromPoint(x, y) as Element[])
      .map((element) => element.closest<HTMLElement>('[data-line]'))
      .find(Boolean);
    const known = diffs.get(
      hit.closest<HTMLElement>('[data-diff]')?.dataset.diff ?? '',
    );
    if (row && known) {
      const number = Number(row.dataset.line);
      const side = row.dataset.lineType?.includes('deletion')
        ? 'deletions'
        : 'additions';
      return {
        target: {
          kind: 'lines',
          window,
          path: known.path,
          change: known.change,
          side,
          start: number,
          end: number,
          quote: quoteLines(known.diff, side, number, number),
        },
        rect: row.getBoundingClientRect(),
      };
    }
  }

  const entry = hit.closest<HTMLElement>('[data-entry]');
  if (entry) {
    const step =
      entry.classList.contains('tool') || entry.classList.contains('thought');
    // A reply is several blocks: the one under the pointer, unless it is on
    // the speaker's name, which stands for the whole message.
    const block =
      step || hit.closest('.plate') ? null : hit.closest<HTMLElement>(BLOCKS);
    if (block && entry.contains(block)) {
      const range = document.createRange();
      range.selectNodeContents(block);
      const target = textTarget(range);
      if (target) return { target, rect: block.getBoundingClientRect() };
    }
    return {
      target: {
        kind: 'entry',
        window,
        entry: entry.dataset.entry!,
        step,
        quote: excerpt(entry.innerText),
      },
      rect: entry.getBoundingClientRect(),
    };
  }
  return {
    target: { kind: 'window', window },
    rect: hit.closest('.window-slot')!.getBoundingClientRect(),
  };
}

/** How far, in the page's pixels, the page's last answer may be from the pointer and still count. */
const NEAR = 24;

/**
 * The part of an artifact's page under a point, as the page last said. The
 * page answers a moment later, so a drag reads the answer to its last move.
 */
function pagePart(
  window: string,
  page: PageHost,
  x: number,
  y: number,
): { target: Target; rect: DOMRect } | undefined {
  const { rect, scale } = page.frameBox() ?? {};
  if (
    !rect ||
    !scale ||
    x < rect.left ||
    x > rect.right ||
    y < rect.top ||
    y > rect.bottom
  )
    return undefined;
  page.point(x, y);
  const answer = page.pointed;
  if (
    !answer?.selector ||
    Math.hypot(
      answer.x - (x - rect.left) / scale,
      answer.y - (y - rect.top) / scale,
    ) > NEAR
  )
    return undefined;
  const shown = page.onScreen(answer.rect);
  if (!shown) return undefined;
  const at = { window, selector: answer.selector, version: page.version };
  const target: Target = answer.passage
    ? { kind: 'passage', ...at, ...answer.passage }
    : { kind: 'element', ...at, quote: answer.quote };
  return { target, rect: shown };
}

/** Where a part of an artifact's page is on screen, held inside the page, or nothing while it is out of sight. */
function pageBox(target: Extract<Target, { kind: 'element' }>): DOMRect | null {
  const page = pageHosts.get(target.window);
  if (!page) return null;
  page.watch(target.selector);
  const part = page.rects.get(target.selector);
  const frame = page.frameBox()?.rect;
  const rect = part && page.onScreen(part);
  return rect && frame ? intersect(rect, frame) : null;
}

/** The lines of a passage of an artifact's page on screen, held inside the page. */
function pageLines(target: PassageTarget): DOMRect[] {
  const page = pageHosts.get(target.window);
  const frame = page?.frameBox()?.rect;
  if (!page || !frame) return [];
  const spans = page.passages.get(page.watchPassage(target)) ?? [];
  return spans.flatMap(
    (span) => intersect(page.onScreen(span) ?? frame, frame) ?? [],
  );
}

/**
 * The lines a passage covers on screen, held inside the window and whatever
 * scrolls it, for drawing its tint; null for targets that are not passages.
 */
export function targetLines(target: Target): DOMRect[] | null {
  if (target.kind === 'passage') return pageLines(target);
  if (target.kind !== 'text') return null;
  const range = textRange(target);
  return range ? rangeLines(range) : [];
}

/** The lines a range of the client's text covers on screen, held inside whatever scrolls it. */
function rangeLines(range: Range): DOMRect[] {
  const container = range.commonAncestorContainer;
  const frame = frameOf(
    container instanceof Element ? container : container.parentElement!,
  );
  if (!frame) return [];
  // A range also lists the boxes of elements it holds whole; only the lines of text count.
  const all = [...range.getClientRects()]
    .filter((line) => line.width > 0)
    .slice(0, 200);
  // Sorted by top, what a box holds lies between its own top and bottom.
  const order = all
    .map((_, index) => index)
    .sort((a, b) => all[a].top - all[b].top);
  const holds = (rect: DOMRect, other: DOMRect) =>
    other.top >= rect.top &&
    other.bottom <= rect.bottom &&
    other.left >= rect.left &&
    other.right <= rect.right &&
    (other.width < rect.width || other.height < rect.height);
  const whole = new Set<DOMRect>();
  order.forEach((at, position) => {
    const rect = all[at];
    let first = position;
    while (first > 0 && all[order[first - 1]].top === rect.top) first--;
    for (
      let next = first;
      next < order.length && all[order[next]].top <= rect.bottom;
      next++
    ) {
      if (next !== position && holds(rect, all[order[next]])) {
        whole.add(rect);
        break;
      }
    }
  });
  return all.flatMap((line) =>
    whole.has(line) ? [] : (intersect(line, frame) ?? []),
  );
}

export function targetAt(x: number, y: number): Target | undefined {
  return pick(x, y)?.target;
}

/** The element a target points at now, when it is on screen. */
function anchorOf(target: Target): Element | null {
  if (!drawing) return findAnchor(target);
  const key =
    target.kind === 'lines'
      ? `${target.window}\0${target.path}\0${target.change}\0${target.side}\0${target.end}`
      : `${target.kind}\0${target.window}\0${'entry' in target ? target.entry : ''}`;
  if (!drawing.anchors.has(key)) drawing.anchors.set(key, findAnchor(target));
  return drawing.anchors.get(key)!;
}

function findAnchor(target: Target): Element | null {
  const window = windowNode(target.window);
  if (
    !window ||
    target.kind === 'window' ||
    target.kind === 'element' ||
    target.kind === 'passage'
  )
    return window;
  if (target.kind === 'entry')
    return (
      window.querySelector(`[data-entry="${CSS.escape(target.entry)}"]`) ??
      window
    );
  if (target.kind === 'text') return scopeOf(target);
  const host = window.querySelector(
    `[data-diff="${CSS.escape(diffKey(target.window, target.path, target.change))}"] diffs-container`,
  );
  const rows = [
    ...(host?.shadowRoot?.querySelectorAll<HTMLElement>(
      `[data-line="${target.end}"]`,
    ) ?? []),
  ];
  const deletion = target.side === 'deletions';
  return (
    rows.find(
      (row) =>
        (row.dataset.lineType?.includes('deletion') ?? false) === deletion,
    ) ??
    rows[0] ??
    host ??
    window
  );
}

/**
 * Where a target sits on screen, held inside the window and whatever scrolls
 * it, or nothing while it is scrolled out of sight or is the whole window. A
 * passage that cannot be found any more falls back to the entry it was in.
 */
export function targetBox(target: Target): DOMRect | null {
  if (target.kind === 'window') return null;
  if (target.kind === 'element') return pageBox(target);
  if (target.kind === 'passage') return union(pageLines(target));
  const first = anchorOf(target);
  if (!first) return null;
  let rect = first.getBoundingClientRect();
  if (target.kind === 'text') {
    const range = textRange(target);
    if (range) rect = range.getBoundingClientRect();
    else if (first.classList.contains('window-slot')) return null;
  }
  if (target.kind === 'lines' && target.start !== target.end) {
    const top = anchorOf({
      ...target,
      end: target.start,
    })?.getBoundingClientRect();
    if (top)
      rect = new DOMRect(
        rect.left,
        Math.min(top.top, rect.top),
        rect.width,
        Math.max(top.bottom, rect.bottom) - Math.min(top.top, rect.top),
      );
  }
  const frame = frameOf(first);
  return frame ? intersect(rect, frame) : rect;
}

/**
 * The point on screen a tie should end at: the target's left or right edge,
 * whichever faces the note, held inside the window and whatever scrolls it;
 * `far` is how far past that the target really is, scrolled out of sight, as
 * a share of all there is to scroll (0 in sight, 1 a whole scroll away).
 */
export function anchorPoint(
  target: Target,
  from: { x: number; y: number },
): { x: number; y: number; far: number } | null {
  const anchor = anchorOf(target);
  if (!anchor) return null;
  if (target.kind === 'element' || target.kind === 'passage') {
    const node = anchor.getBoundingClientRect();
    const part = targetBox(target);
    return {
      x: from.x > node.left + node.width / 2 ? node.right : node.left,
      y: part ? part.top + Math.min(part.height / 2, 12) : node.top + 22,
      far: 0,
    };
  }
  const root = anchor.getRootNode();
  const light = root instanceof ShadowRoot ? root.host : anchor;
  const node = light.closest('.window-slot')?.getBoundingClientRect();
  const frame = frameOf(anchor);
  const rect =
    (target.kind === 'text' && textRange(target)?.getBoundingClientRect()) ||
    anchor.getBoundingClientRect();
  const y =
    target.kind === 'window'
      ? rect.top + 22
      : rect.top + Math.min(rect.height / 2, 12);
  const held = frame
    ? Math.min(frame.bottom - 6, Math.max(frame.top + 6, y))
    : y;
  const box = node ?? rect;
  const x = from.x > box.left + box.width / 2 ? box.right : box.left;
  const view = scrollerOf(anchor);
  const scale = frame && view ? frame.height / view.clientHeight || 1 : 1;
  const length = view ? (view.scrollHeight - view.clientHeight) * scale : 0;
  return {
    x,
    y: held,
    far: length > 0 ? Math.min(1, Math.abs(y - held) / length) : 0,
  };
}

/** A passage or part as a few words, for a label. */
function words(quote: string): string {
  const line = tidy(quote).split('\n')[0];
  return line.length > 40 ? `${line.slice(0, 40)}…` : line;
}

/** How a note names its target, short. */
export function describe(
  target: Target | undefined,
  title: (window: string) => string,
): string {
  if (!target) return 'a loose note';
  if (target.kind === 'window') return `on ${title(target.window)}`;
  if (target.kind === 'entry')
    return `on ${target.step ? 'a step' : 'a message'} in ${title(target.window)}`;
  if (
    target.kind === 'element' ||
    target.kind === 'text' ||
    target.kind === 'passage'
  )
    return `on “${words(target.quote)}” in ${title(target.window)}`;
  return `on ${linesName(target)}`;
}

/** What a note is on, as few words as a chip holds: the passage, the lines, or the window. */
export function chip(
  target: Target,
  title: (window: string) => string,
): string {
  if (target.kind === 'window') return title(target.window);
  if (target.kind === 'entry')
    return target.step ? 'a step' : `“${words(target.quote)}”`;
  if (target.kind === 'lines') return linesName(target);
  return `“${words(target.quote)}”`;
}

function linesName(target: Extract<Target, { kind: 'lines' }>): string {
  const name = target.path.split('/').pop();
  return `${name}:${target.start === target.end ? target.start : `${target.start}–${target.end}`}${target.side === 'deletions' ? ' (removed)' : ''}`;
}
