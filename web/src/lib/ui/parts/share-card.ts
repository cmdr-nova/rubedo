// Draws a share card: a picture of a few figures to post, painted on a canvas
// in the page's own colour roles and fonts, so nothing leaves the browser.
// ShareCard.svelte shows it and turns it into a PNG.

export interface ShareCardSpec {
  /** The small line at the top, in the accent. */
  kicker: string;
  /** The big words under it, such as a year. */
  title: string;
  /** A name and a sentence under the title. */
  lead?: { name: string; blurb: string };
  /** Small pills under the lead, such as badges. */
  tags?: string[];
  /** A kaomoji and what it is, at the foot of the left column. */
  badge?: { face: string; label: string };
  /** Up to four figures, two by two on the right. */
  figures: { label: string; value: string }[];
  /** The signature at the bottom end. */
  mark: string;
}

export const SHARE_WIDTH = 1200;
export const SHARE_HEIGHT = 675;

interface Look {
  surface: string;
  raised: string;
  soft: string;
  accentText: string;
  text: string;
  muted: string;
  accent: string;
  glow: string;
  sans: string;
  face: string;
  dark: boolean;
}

/** The colour roles and fonts `element` is drawn in now. */
function lookOf(element: Element): Look {
  const style = getComputedStyle(element);
  const role = (name: string) => style.getPropertyValue(name).trim();
  return {
    surface: role('--surface'),
    raised: role('--raised'),
    soft: role('--accent-soft'),
    accentText: role('--accent-text') || role('--accent'),
    text: role('--text'),
    muted: role('--muted'),
    accent: role('--accent'),
    glow: role('--you'),
    sans: role('--sans') || 'system-ui, sans-serif',
    face: role('--face') || role('--sans') || 'system-ui, sans-serif',
    dark: document.documentElement.dataset.theme === 'dark',
  };
}

/** Sets the font, shrinking from `size` until `text` fits `width`, and returns the size used. */
function fit(
  context: CanvasRenderingContext2D,
  text: string,
  width: number,
  size: number,
  weight: number,
  family: string,
  least = size * 0.5,
): number {
  let at = size;
  for (; at > least; at -= 2) {
    context.font = `${weight} ${at}px ${family}`;
    if (context.measureText(text).width <= width) return at;
  }
  context.font = `${weight} ${least}px ${family}`;
  return least;
}

/** Breaks `text` into lines no wider than `width` in the current font, at most `most` of them. */
function lines(
  context: CanvasRenderingContext2D,
  text: string,
  width: number,
  most: number,
): string[] {
  const out: string[] = [];
  let line = '';
  for (const word of text.split(/\s+/)) {
    const next = line ? `${line} ${word}` : word;
    if (line && context.measureText(next).width > width) {
      out.push(line);
      line = word;
    } else line = next;
  }
  if (line) out.push(line);
  if (out.length > most) {
    out.length = most;
    out[most - 1] = `${out[most - 1].replace(/\s*\S+$/, '')}…`;
  }
  return out;
}

function glow(
  context: CanvasRenderingContext2D,
  x: number,
  y: number,
  radius: number,
  colour: string,
  strength: number,
) {
  const gradient = context.createRadialGradient(x, y, 0, x, y, radius);
  gradient.addColorStop(0, colour);
  gradient.addColorStop(1, 'transparent');
  context.globalAlpha = strength;
  context.fillStyle = gradient;
  context.fillRect(0, 0, SHARE_WIDTH, SHARE_HEIGHT);
  context.globalAlpha = 1;
}

/** Paints `spec` onto `canvas` at `scale` times 1200 by 675, in the colours `element` has now. */
export function drawShareCard(
  canvas: HTMLCanvasElement,
  spec: ShareCardSpec,
  scale: number,
  element: Element = canvas,
): void {
  const look = lookOf(element);
  canvas.width = SHARE_WIDTH * scale;
  canvas.height = SHARE_HEIGHT * scale;
  const context = canvas.getContext('2d');
  if (!context) return;
  context.scale(scale, scale);
  context.textBaseline = 'alphabetic';

  context.fillStyle = look.surface;
  context.fillRect(0, 0, SHARE_WIDTH, SHARE_HEIGHT);
  // On a dark ground a faint colour reads as grey; screen keeps it a light.
  context.globalCompositeOperation = look.dark ? 'screen' : 'source-over';
  glow(context, 180, 90, 620, look.accent, look.dark ? 0.34 : 0.3);
  glow(context, 1080, 640, 640, look.glow, look.dark ? 0.26 : 0.24);
  context.globalCompositeOperation = 'source-over';

  const pad = 72;
  const left = 560;
  context.fillStyle = look.accent;
  context.font = `600 26px ${look.sans}`;
  context.fillText(spec.kicker, pad, pad + 26);

  context.fillStyle = look.text;
  fit(context, spec.title, left - pad, 150, 700, look.sans, 72);
  context.fillText(spec.title, pad, 260);

  if (spec.lead) {
    fit(context, spec.lead.name, left - pad, 44, 600, look.sans, 28);
    context.fillText(spec.lead.name, pad, 336);
    context.fillStyle = look.muted;
    context.font = `400 24px ${look.sans}`;
    lines(context, spec.lead.blurb, left - pad - 20, 2).forEach((line, at) =>
      context.fillText(line, pad, 378 + at * 34),
    );
  }

  let x = pad;
  context.font = `500 20px ${look.sans}`;
  for (const tag of spec.tags ?? []) {
    const width = context.measureText(tag).width + 32;
    if (x + width > left - 20) break;
    context.fillStyle = look.soft;
    context.beginPath();
    context.roundRect(x, 438, width, 40, 20);
    context.fill();
    context.fillStyle = look.accentText;
    context.fillText(tag, x + 16, 465);
    x += width + 10;
  }

  if (spec.badge) {
    context.fillStyle = look.accent;
    fit(context, spec.badge.face, left - pad, 64, 600, look.face, 36);
    context.fillText(spec.badge.face, pad, SHARE_HEIGHT - pad - 44);
    context.fillStyle = look.muted;
    context.font = `400 22px ${look.sans}`;
    context.fillText(spec.badge.label, pad, SHARE_HEIGHT - pad);
  }

  const gap = 20;
  const tileWidth = (SHARE_WIDTH - pad - left - gap) / 2;
  const tileHeight = 156;
  const shown = spec.figures.slice(0, 4);
  const rows = Math.ceil(shown.length / 2);
  const top = (SHARE_HEIGHT - rows * tileHeight - (rows - 1) * gap) / 2;
  shown.forEach((entry, at) => {
    const x = left + (at % 2) * (tileWidth + gap);
    const y = top + Math.floor(at / 2) * (tileHeight + gap);
    context.save();
    if (!look.dark) {
      context.shadowColor = 'rgba(0, 0, 0, 0.08)';
      context.shadowBlur = 32;
      context.shadowOffsetY = 8;
    }
    context.fillStyle = look.raised;
    context.beginPath();
    context.roundRect(x, y, tileWidth, tileHeight, 24);
    context.fill();
    context.restore();
    context.fillStyle = look.text;
    fit(context, entry.value, tileWidth - 56, 46, 600, look.sans, 24);
    context.fillText(entry.value, x + 28, y + 82);
    context.fillStyle = look.muted;
    context.font = `400 22px ${look.sans}`;
    context.fillText(entry.label, x + 28, y + 122);
  });

  context.fillStyle = look.muted;
  context.font = `500 22px ${look.sans}`;
  context.textAlign = 'end';
  context.fillText(spec.mark, SHARE_WIDTH - pad, SHARE_HEIGHT - pad);
  context.textAlign = 'start';
}

/**
 * `spec` as a 1200 by 675 PNG in the colours `element` has now: the size a
 * post shows, and small enough for an image upload (gradients compress badly,
 * so twice the size passes 2 MB).
 */
export function shareCardPng(
  spec: ShareCardSpec,
  element: Element,
): Promise<Blob> {
  const canvas = document.createElement('canvas');
  drawShareCard(canvas, spec, 1, element);
  return new Promise((done, fail) =>
    canvas.toBlob(
      (blob) =>
        blob ? done(blob) : fail(new Error('could not make the picture')),
      'image/png',
    ),
  );
}
