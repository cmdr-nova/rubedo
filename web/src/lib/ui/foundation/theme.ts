// The theme engine. A palette's three seeds and contrast make every colour
// role the client paints with. Text, edge, focus and speaker colours are
// solved against the surfaces they sit on until they meet their WCAG floor, so
// any colours a person picks stay readable. Pure: first-paint.ts inlines it.

export type ThemeMode = 'light' | 'dark';

export interface Seeds {
  background: string;
  foreground: string;
  accent: string;
  /** Overrides for the success, danger and "you" colours; empty derives them. */
  added?: string;
  danger?: string;
  you?: string | null;
  /** 0 to 100: how far surfaces and secondary text step from the ground. */
  contrast: number;
}

type RGB = [number, number, number];
type Lab = [number, number, number];

const hex = (h: string): RGB => {
  const s = h.replace('#', '');
  return [0, 2, 4].map((i) => parseInt(s.slice(i, i + 2), 16) / 255) as RGB;
};
const toHex = (c: RGB): string =>
  '#' +
  c
    .map((v) =>
      Math.round(Math.min(1, Math.max(0, v)) * 255)
        .toString(16)
        .padStart(2, '0'),
    )
    .join('');
const lin = (v: number) =>
  v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
const gam = (v: number) =>
  v <= 0.0031308 ? 12.92 * v : 1.055 * v ** (1 / 2.4) - 0.055;

function toOklab(rgb: RGB): Lab {
  const [r, g, b] = rgb.map(lin);
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  return [
    0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s,
    1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s,
    0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s,
  ];
}
function fromOklab([L, a, b]: Lab): RGB {
  const l = (L + 0.3963377774 * a + 0.2158037573 * b) ** 3;
  const m = (L - 0.1055613458 * a - 0.0638541728 * b) ** 3;
  const s = (L - 0.0894841775 * a - 1.291485548 * b) ** 3;
  return [
    4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
    -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
    -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s,
  ].map(gam) as RGB;
}

/** The colour `t` of the way from `a` to `b`, mixed in OKLab. */
export function mix(a: string, b: string, t: number): string {
  const A = toOklab(hex(a));
  const B = toOklab(hex(b));
  return toHex(fromOklab(A.map((v, i) => v + (B[i] - v) * t) as Lab));
}

/** Turns a colour's hue by `deg` in OKLCH, keeping its lightness, and its chroma unless given. */
/** `base` tinted `t` of the way toward `seed`, keeping the seed's hue: a plain mix greys out when the two hues are opposite. */
function toward(base: string, seed: string, t: number): string {
  const [L1] = toOklab(hex(base));
  const [L2, a, b] = toOklab(hex(seed));
  return toHex(fromOklab([L1 + (L2 - L1) * t, a * t, b * t]));
}

function rotate(c: string, deg: number, chroma?: number): string {
  const [L, a, b] = toOklab(hex(c));
  const C = chroma ?? Math.hypot(a, b);
  const h = Math.atan2(b, a) + (deg * Math.PI) / 180;
  return toHex(fromOklab([L, C * Math.cos(h), C * Math.sin(h)]));
}

const luminance = (h: string) => {
  const [r, g, b] = hex(h).map(lin);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};

/** The WCAG contrast ratio of two colours. */
export function contrast(a: string, b: string): number {
  const x = luminance(a);
  const y = luminance(b);
  return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05);
}

const meets = (c: string, floor: number, grounds: string[]) =>
  grounds.every((g) => contrast(c, g) >= floor);

/** The colour nearest `from`, on the way to `to`, that meets `floor` on every ground. */
function solve(from: string, to: string, floor: number, grounds: string[]) {
  if (meets(from, floor, grounds)) return from;
  if (!meets(to, floor, grounds)) return to;
  let lo = 0;
  let hi = 1;
  for (let i = 0; i < 24; i++) {
    const m = (lo + hi) / 2;
    if (meets(mix(from, to, m), floor, grounds)) hi = m;
    else lo = m;
  }
  return mix(from, to, hi);
}

/** Moves a colour's lightness away from the grounds, keeping its hue, until it meets `floor`. */
function fit(c: string, floor: number, grounds: string[], dark: boolean) {
  const [L, a, b] = toOklab(hex(c));
  let last = c;
  for (let i = 0; i <= 60; i++) {
    last = toHex(fromOklab([dark ? L + i * 0.008 : L - i * 0.008, a, b]));
    if (meets(last, floor, grounds)) return last;
  }
  return solve(last, dark ? '#ffffff' : '#000000', floor, grounds);
}

/** Every colour role for a palette in a mode, as custom properties for <html>. */
export function themeVariables(
  seeds: Seeds,
  mode: ThemeMode,
): Record<string, string> {
  const dark = mode === 'dark';
  const k = seeds.contrast / 100;
  const K = 0.5 + k;
  const fg = seeds.foreground;
  const bg = seeds.background;
  const surface = dark ? mix(bg, fg, 0.05 * K) : mix(bg, '#ffffff', 0.78);
  const rail = dark ? mix(bg, '#000000', 0.2 * K) : mix(bg, fg, 0.03 * K);
  const raised = dark
    ? mix(surface, fg, 0.12 * K)
    : mix(surface, '#ffffff', 0.6);
  const field = dark ? mix(surface, fg, 0.05 * K) : mix(surface, fg, 0.06 * K);
  const well = dark
    ? mix(surface, '#000000', 0.16 * K)
    : mix(surface, fg, 0.05 * K);
  const titleBar = mix(surface, fg, (dark ? 0.025 : 0.02) * K);
  const fill = fit(seeds.accent, 3, [surface, bg, raised], dark);
  const accentSoft = mix(surface, fill, dark ? 0.18 : 0.12);
  const tint = dark ? mix(surface, fill, 0.1) : mix(field, fill, 0.07);
  const reading = [
    surface,
    field,
    bg,
    rail,
    raised,
    well,
    titleBar,
    accentSoft,
    tint,
  ];
  const text = fit(fg, 7, reading, dark);
  const muted = solve(mix(fg, surface, 0.4 - 0.3 * k), text, 4.5, reading);
  const faint = solve(mix(fg, surface, 0.62 - 0.3 * k), muted, 3, reading);
  const edge = solve(mix(fg, surface, 0.72 - 0.25 * k), faint, 3, [
    surface,
    bg,
  ]);
  // The client paints words and fills with one accent, so it is the one that reads as text.
  const accent = fit(fill, 4.5, [accentSoft, surface, bg, rail, tint], dark);
  const onAccent = ['#ffffff', '#000000', surface, text].sort(
    (a, b) => contrast(b, accent) - contrast(a, accent),
  )[0];
  const focus = fit(accent, 3, [surface, bg, field], dark);
  const tone = (seed: string) => {
    const soft = toward(surface, seed, dark ? 0.16 : 0.11);
    return [fit(seed, 4.5, [surface, soft, bg], dark), soft];
  };
  const [success, successSoft] = tone(
    seeds.added || (dark ? '#c1dd4a' : '#4f7a26'),
  );
  const [danger, dangerSoft] = tone(
    seeds.danger || (dark ? '#ff8b79' : '#ce2700'),
  );
  const [warning, warningSoft] = tone(dark ? '#f0b65a' : '#9a5b00');
  const speakers = [surface, field, bg];
  const speaker = (turn: number) =>
    fit(rotate(fill, turn, 0.12), 4.5, speakers, dark);
  const you = seeds.you ? fit(seeds.you, 4.5, speakers, dark) : speaker(-130);
  const diffAdd = mix(well, success, dark ? 0.16 : 0.13);
  const diffDel = mix(well, danger, dark ? 0.15 : 0.11);
  const diffAddStrong = mix(well, success, dark ? 0.3 : 0.24);
  const diffDelStrong = mix(well, danger, dark ? 0.3 : 0.22);
  // Code is read on the well and on every diff line, so its colours clear all of them.
  const code = [well, diffAdd, diffDel, diffAddStrong, diffDelStrong];
  const codeColour = (colour: string) => fit(colour, 4.5, code, dark);
  return {
    '--ground': bg,
    '--rail': rail,
    '--surface': surface,
    '--raised': raised,
    '--field': field,
    '--well': well,
    '--title-bar': titleBar,
    '--text': text,
    '--muted': muted,
    '--faint': faint,
    '--edge': edge,
    '--line': mix(surface, fg, (dark ? 0.16 : 0.13) * K),
    '--accent': accent,
    '--accent-soft': accentSoft,
    '--on-accent': onAccent,
    '--tint': tint,
    '--focus': focus,
    '--success': success,
    '--success-soft': successSoft,
    '--danger': danger,
    '--danger-soft': dangerSoft,
    '--warning': warning,
    '--warning-soft': warningSoft,
    '--agent': accent,
    '--you': you,
    '--subagent': speaker(-70),
    '--peer': speaker(85),
    '--brand-from': accent,
    '--brand-to': fit(rotate(fill, 40, 0.16), 4.5, [surface, bg, rail], dark),
    '--diff-add': diffAdd,
    '--diff-del': diffDel,
    '--diff-add-strong': diffAddStrong,
    '--diff-del-strong': diffDelStrong,
    '--code-text': codeColour(text),
    '--code-comment': solve(muted, text, 4.5, code),
    '--code-keyword': codeColour(accent),
    '--code-string': codeColour(success),
    '--code-number': codeColour(warning),
    '--code-function': codeColour(rotate(fill, -70, 0.12)),
    '--code-type': codeColour(rotate(fill, -130, 0.12)),
  };
}
