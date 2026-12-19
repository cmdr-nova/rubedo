// albedo theme engine. Three seeds and a contrast preference make every colour token;
// text, edge and focus colours are solved so each meets its WCAG floor on the surfaces it sits on.
const hex = (h) => {
  h = h.replace('#', '');
  if (h.length === 3) h = [...h].map((c) => c + c).join('');
  return [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16) / 255);
};
const toHex = (c) =>
  '#' +
  c
    .map((v) =>
      Math.round(Math.min(1, Math.max(0, v)) * 255)
        .toString(16)
        .padStart(2, '0'),
    )
    .join('');
const lin = (v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
const gam = (v) =>
  v <= 0.0031308 ? 12.92 * v : 1.055 * v ** (1 / 2.4) - 0.055;
function toOklab(rgb) {
  const [r, g, b] = rgb.map(lin);
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b),
    m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b),
    s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  return [
    0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s,
    1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s,
    0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s,
  ];
}
function fromOklab([L, a, b]) {
  const l = (L + 0.3963377774 * a + 0.2158037573 * b) ** 3,
    m = (L - 0.1055613458 * a - 0.0638541728 * b) ** 3,
    s = (L - 0.0894841775 * a - 1.291485548 * b) ** 3;
  return [
    4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
    -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
    -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s,
  ].map(gam);
}
const mix = (a, b, t) => {
  const A = toOklab(hex(a)),
    B = toOklab(hex(b));
  return toHex(fromOklab(A.map((v, i) => v + (B[i] - v) * t)));
};
const over = (fg, alpha, bg) => mix(bg, fg, alpha);
// turn a colour's hue in OKLCH by `deg`, keeping its lightness and chroma
const rotate = (c, deg, chroma) => {
  const [L, a, b] = toOklab(hex(c));
  const C = chroma ?? Math.hypot(a, b),
    h = Math.atan2(b, a) + (deg * Math.PI) / 180;
  return toHex(fromOklab([L, C * Math.cos(h), C * Math.sin(h)]));
};
const L = (h) => {
  const [r, g, b] = hex(h).map(lin);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
const contrast = (a, b) => {
  const x = L(a),
    y = L(b);
  return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05);
};
// The colour nearest `from` on the way to `to` that meets `floor` against every background.
function solve(from, to, floor, bgs) {
  let lo = 0,
    hi = 1;
  if (bgs.every((bg) => contrast(from, bg) >= floor)) return from;
  if (!bgs.every((bg) => contrast(to, bg) >= floor)) return to;
  for (let i = 0; i < 24; i++) {
    const m = (lo + hi) / 2;
    if (bgs.every((bg) => contrast(mix(from, to, m), bg) >= floor)) hi = m;
    else lo = m;
  }
  return mix(from, to, hi);
}
// Push a colour's lightness away from the backgrounds until it meets the floor, keeping its hue.
function reach(color, floor, bgs, dark) {
  return solve(color, dark ? '#ffffff' : '#000000', floor, bgs);
}
function fit(color, floor, bgs, dark) {
  // like reach, but toward the ink direction with chroma kept
  const lab = toOklab(hex(color));
  let best = color;
  for (let i = 0; i <= 60; i++) {
    const Lx = dark ? lab[0] + i * 0.008 : lab[0] - i * 0.008;
    const c = toHex(fromOklab([Lx, lab[1], lab[2]]));
    best = c;
    if (bgs.every((bg) => contrast(c, bg) >= floor)) return c;
  }
  return reach(best, floor, bgs, dark);
}

export function deriveTheme({
  bg,
  fg,
  accent,
  contrast: k = 0.45,
  mode = 'light',
}) {
  const dark = mode === 'dark',
    K = 0.5 + k;
  const t = {};
  t.ground = bg;
  t.rail = dark ? mix(bg, '#000000', 0.2 * K) : mix(bg, fg, 0.03 * K);
  t.surface = dark ? mix(bg, fg, 0.05 * K) : mix(bg, '#ffffff', 0.78);
  t.raised = dark
    ? mix(t.surface, fg, 0.12 * K)
    : mix(t.surface, '#ffffff', 0.6);
  t.field = dark ? mix(t.surface, fg, 0.05 * K) : mix(t.surface, fg, 0.06 * K);
  t.well = dark
    ? mix(t.surface, '#000000', 0.16 * K)
    : mix(t.surface, fg, 0.05 * K);
  t.accent = fit(accent, 3, [t.surface, t.ground, t.raised], dark); // fills and indicators
  t.accentSoft = mix(t.surface, t.accent, dark ? 0.18 : 0.12); // selected rows, chips
  t.tint = dark ? mix(t.surface, t.accent, 0.1) : mix(t.field, t.accent, 0.07); // bubbles, questions, cards that wait on you
  const reading = [
    t.surface,
    t.field,
    t.ground,
    t.rail,
    t.raised,
    t.well,
    t.accentSoft,
    t.tint,
  ];
  t.text = fit(fg, 7, reading, dark);
  // muted: as far toward the surface as the preference asks, never under 4.5:1 anywhere text sits
  t.muted = solve(mix(fg, t.surface, 0.4 - 0.3 * k), t.text, 4.5, reading);
  // faint: icons, disabled text and decoration; 3:1, the floor for non-text
  t.faint = solve(mix(fg, t.surface, 0.62 - 0.3 * k), t.muted, 3, reading);
  // edge: the boundary of a control you must find (fields, checkboxes, switches): 3:1 on the surface around it
  t.edge = solve(mix(fg, t.surface, 0.72 - 0.25 * k), t.faint, 3, [
    t.surface,
    t.ground,
  ]);
  t.line = mix(t.surface, fg, (dark ? 0.16 : 0.13) * K); // separators; decoration, no floor
  // washes laid over whatever is under them (a row on the rail, a button on a field)
  t.hover = `color-mix(in oklab, ${fg} ${(5 * K).toFixed(2)}%, transparent)`;
  t.pressed = `color-mix(in oklab, ${fg} ${(9 * K).toFixed(2)}%, transparent)`;
  t.accentText = fit(
    t.accent,
    4.5,
    [t.accentSoft, t.surface, t.ground, t.rail, t.tint],
    dark,
  ); // words in the accent
  const onA = [t.surface, dark ? '#000000' : '#ffffff', t.text].sort(
    (a, b) => contrast(b, t.accent) - contrast(a, t.accent),
  );
  t.onAccent = onA[0];
  t.focus = fit(t.accent, 3, [t.surface, t.ground, t.field], dark);
  const sem = {
    danger: dark ? '#ff8b79' : '#ce2700',
    success: dark ? '#b5d65a' : '#4f7a26',
    warning: dark ? '#f0b65a' : '#9a5b00',
    info: t.accent,
  };
  for (const [name, c] of Object.entries(sem)) {
    const soft = mix(t.surface, c, dark ? 0.16 : 0.11);
    t[name] = fit(c, 4.5, [t.surface, soft, t.ground], dark);
    t[name + 'Soft'] = soft;
  }
  // code: diff lines are tinted wells; every syntax colour is solved on the well and on both kinds of line
  t.diffAdd = mix(t.well, t.success, dark ? 0.16 : 0.13);
  t.diffDel = mix(t.well, t.danger, dark ? 0.15 : 0.11);
  t.diffAddStrong = mix(t.well, t.success, dark ? 0.3 : 0.24);
  t.diffDelStrong = mix(t.well, t.danger, dark ? 0.3 : 0.22);
  const code = [t.well, t.diffAdd, t.diffDel, t.diffAddStrong, t.diffDelStrong];
  t.codeText = fit(t.text, 4.5, code, dark);
  t.codeComment = solve(t.muted, t.text, 4.5, code);
  for (const [name, c] of [
    ['codeKeyword', t.accent],
    ['codeString', t.success],
    ['codeNumber', t.warning],
    ['codeFunction', rotate(t.accent, -70, 0.12)],
    ['codeType', rotate(t.accent, -130, 0.12)],
  ])
    t[name] = fit(c, 4.5, code, dark);
  t.scrim = dark
    ? 'rgb(0 0 0 / .5)'
    : `color-mix(in oklab, ${bg} 60%, transparent)`;
  t.shade = dark ? '#000000' : mix(fg, '#000000', 0.3);
  // who is speaking: albedo in the accent, you a turn away from it, subagents and peers further round
  t.agent = t.accentText;
  for (const [name, turn] of [
    ['you', -130],
    ['subagent', -70],
    ['peer', 85],
  ])
    t[name] = fit(
      rotate(t.accent, turn, 0.12),
      4.5,
      [t.surface, t.field, t.ground],
      dark,
    );
  t.brandFrom = t.accentText;
  t.brandTo = fit(
    rotate(t.accent, 40, 0.16),
    4.5,
    [t.surface, t.ground, t.rail],
    dark,
  );
  return t;
}
const kebab = (s) => s.replace(/[A-Z]/g, (m) => '-' + m.toLowerCase());
export function applyTheme(el, t) {
  for (const [k, v] of Object.entries(t))
    if (v) el.style.setProperty('--' + kebab(k), v);
}
export { contrast, mix, rotate };
