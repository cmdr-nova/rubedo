// Applies the saved theme, colours, text size, and fonts before the first
// paint, so a custom or dark theme never flashes the default and the pairing
// screens use them before the workspace loads. prefs.svelte.ts keeps them
// after. vite.config.ts writes this inline into index.html, so it only reads
// storage and imports nothing but pure rules.
import { FONT_FALLBACK, fontStack } from './lib/fonts';
import { readText, textScales } from './lib/type';

let prefs: Record<string, any> = {};
try {
  const cookie = document.cookie
    .split('; ')
    .find((part) => part.startsWith('albedo_prefs='));
  prefs =
    JSON.parse(
      cookie
        ? decodeURIComponent(cookie.slice(13))
        : localStorage.getItem('albedo.prefs.v4') || '{}',
    ) || {};
} catch {}
const mode =
  prefs.theme === 'light' || prefs.theme === 'dark'
    ? prefs.theme
    : matchMedia('(prefers-color-scheme: dark)').matches
      ? 'dark'
      : 'light';
const root = document.documentElement;
root.dataset.theme = mode;
for (const [name, value] of Object.entries(textScales(readText(prefs.text))))
  root.style.setProperty(name, value);
for (const [name, key] of [
  ['--sans', 'ui'],
  ['--mono', 'code'],
] as const) {
  const typed = prefs.fonts?.[key];
  const stack = fontStack(
    typeof typed === 'string' ? typed.slice(0, 200) : '',
    FONT_FALLBACK[key],
  );
  if (stack) root.style.setProperty(name, stack);
}
const palette = prefs.palettes?.[mode];
const hex = /^#[0-9a-f]{6}$/i;
if (palette) {
  if (hex.test(palette.accent))
    root.style.setProperty('--seed-accent', palette.accent);
  if (hex.test(palette.background))
    root.style.setProperty('--seed-bg', palette.background);
  if (hex.test(palette.foreground))
    root.style.setProperty('--seed-fg', palette.foreground);
  for (const name of ['added', 'danger', 'you']) {
    if (typeof palette[name] === 'string' && hex.test(palette[name]))
      root.style.setProperty(`--${name}`, palette[name]);
  }
  if (typeof palette.contrast === 'number')
    root.style.setProperty('--contrast', String(palette.contrast / 100));
}
