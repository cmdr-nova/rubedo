// Windows slide from where they were to where a layout change puts them.
// Every window is measured before the change and again on the next frame,
// and each one that moved slides, at its new size and never scaled, from
// the corner of its old box to the corner of its new one; one that grew is
// cut to its old size as it starts and opens out to its right and bottom,
// so what shows goes from the old box to the new. One that shrank starts at
// its old size and narrows (or shortens) to its new one, laying its content
// out as it goes, since there is nothing past its new edge to cut back to. A
// buffered one (a terminal, whose size goes to its shell) takes its size only
// every BUFFER_STEP while the clip still moves on every frame. A move between
// two spots on a canvas is Svelte Flow's, and is left to it.

const DURATION = 200;
/** How long a column key's change glides (tiles/columns.ts): slower than a drop, so a width change reads. */
export const GLIDE = 420;
const CURVE = [0.23, 1, 0.32, 1] as const;
const EASING = `cubic-bezier(${CURVE.join(', ')})`;
/** How often a buffered window takes its size as it shrinks in a slide, in ms. */
export const BUFFER_STEP = 100;
/** How far apart a buffered window's frames are sampled, in ms. */
const SAMPLE = 8;
const RADIUS = 14;

type Seen = { rect: DOMRect; canvas: boolean };

function measure(board: string): Map<HTMLElement, Seen> {
  const seen = new Map<HTMLElement, Seen>();
  for (const host of document.querySelectorAll<HTMLElement>(
    `.window-host[data-window^="${CSS.escape(board)}:"]`,
  )) {
    if (host.closest('.window-parking')) continue;
    const rect = host.getBoundingClientRect();
    if (rect.width && rect.height)
      seen.set(host, { rect, canvas: !!host.closest('.svelte-flow__node') });
  }
  return seen;
}

function same(a: DOMRect, b: DOMRect) {
  return (
    Math.abs(a.left - b.left) < 1 &&
    Math.abs(a.top - b.top) < 1 &&
    Math.abs(a.width - b.width) < 1 &&
    Math.abs(a.height - b.height) < 1
  );
}

/** How far along EASING a slide is at `t`, from 0 to 1. */
function eased(t: number): number {
  const [x1, y1, x2, y2] = CURVE;
  const at = (a: number, b: number, u: number) =>
    3 * a * u * (1 - u) ** 2 + 3 * b * u * u * (1 - u) + u ** 3;
  let low = 0;
  let high = 1;
  for (let i = 0; i < 24; i++) {
    const middle = (low + high) / 2;
    if (at(x1, x2, middle) < t) low = middle;
    else high = middle;
  }
  return at(y1, y2, (low + high) / 2);
}

/**
 * A buffered window's slide, frame by frame: what shows moves on every
 * sample, while the box it is laid out in shrinks only about every BUFFER_STEP,
 * to where the slide has got to, and the clip covers the difference. Each
 * frame holds until the next (`steps`), so nothing between them resizes it.
 */
function bufferedFrames(
  from: DOMRect,
  to: DOMRect,
  zoom: number,
  duration: number,
): Keyframe[] {
  const x = (from.left - to.left) / zoom;
  const y = (from.top - to.top) / zoom;
  const count = Math.max(2, Math.ceil(duration / SAMPLE));
  // Evenly spread, so the last step is not a sliver before the end.
  const steps = Math.max(1, Math.round(duration / BUFFER_STEP));
  return Array.from({ length: count + 1 }, (_, i) => {
    const t = i / count;
    const shown = eased(t);
    const step = i === count ? 1 : eased(Math.floor(t * steps) / steps);
    const size = (a: number, b: number, at: number) =>
      b < a - 1 ? a + (b - a) * at : b;
    const width = size(from.width, to.width, step);
    const height = size(from.height, to.height, step);
    const right = width - (from.width + (to.width - from.width) * shown);
    const bottom = height - (from.height + (to.height - from.height) * shown);
    const frame: Keyframe = {
      offset: t,
      easing: 'steps(1, end)',
      transform: `translate(${x * (1 - shown)}px, ${y * (1 - shown)}px)`,
      clipPath: `inset(0px ${Math.max(0, right) / zoom}px ${Math.max(0, bottom) / zoom}px 0px round ${RADIUS}px)`,
    };
    if (to.width < from.width - 1) frame.width = `${width / zoom}px`;
    if (to.height < from.height - 1) frame.height = `${height / zoom}px`;
    return frame;
  });
}

/** Measures `board`'s windows now, and slides each one that has moved by the next frame, over `duration` ms. */
export function reflow(board: string, duration = DURATION) {
  if (matchMedia('(prefers-reduced-motion: reduce)').matches) return;
  const before = measure(board);
  if (!before.size) return;
  requestAnimationFrame(() => {
    for (const [host, now] of measure(board)) {
      const was = before.get(host);
      if (!was || (was.canvas && now.canvas)) continue;
      const from = was.rect;
      const to = now.rect;
      if (same(from, to)) continue;
      // A window on a canvas is in its zoom: screen pixels over the window's own.
      const zoom = to.width / host.offsetWidth || 1;
      const shrinks = from.width > to.width + 1 || from.height > to.height + 1;
      if (shrinks && host.closest('[data-buffered]')) {
        host.animate(bufferedFrames(from, to, zoom, duration), { duration });
        continue;
      }
      const x = (from.left - to.left) / zoom;
      const y = (from.top - to.top) / zoom;
      // How much of its right and bottom is cut off at the start: what it has grown by.
      const across = Math.max(0, to.width - from.width) / zoom;
      const down = Math.max(0, to.height - from.height) / zoom;
      const start: Keyframe = {
        transform: `translate(${x}px, ${y}px)`,
        clipPath: `inset(0px ${across}px ${down}px 0px round ${RADIUS}px)`,
      };
      const end: Keyframe = {
        transform: 'none',
        clipPath: `inset(0px 0px round ${RADIUS}px)`,
      };
      if (from.width > to.width + 1) {
        start.width = `${from.width / zoom}px`;
        end.width = `${to.width / zoom}px`;
      }
      if (from.height > to.height + 1) {
        start.height = `${from.height / zoom}px`;
        end.height = `${to.height / zoom}px`;
      }
      host.animate([start, end], { duration, easing: EASING });
    }
  });
}
