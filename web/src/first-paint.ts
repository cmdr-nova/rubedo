// Applies the saved theme, colours, text size, and fonts before the first
// paint, so a custom or dark theme never flashes the default and the pairing
// screens use them before the workspace loads. prefs.svelte.ts keeps them
// after. vite.config.ts writes this inline into index.html, so it only reads
// storage and imports nothing but pure rules.
import { FONT_FALLBACK, fontStack } from './lib/ui/foundation/fonts';
import { themeVariables } from './lib/ui/foundation/theme';
import { readText, textScales } from './lib/ui/foundation/type';

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null;
}

let prefs: Record<string, unknown> = {};
try {
  const cookie = document.cookie
    .split('; ')
    .find((part) => part.startsWith('albedo_prefs='));
  const parsed: unknown = JSON.parse(
    cookie
      ? decodeURIComponent(cookie.slice(13))
      : localStorage.getItem('albedo.prefs.v4') || '{}',
  );
  if (isRecord(parsed)) prefs = parsed;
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
const fonts = isRecord(prefs.fonts) ? prefs.fonts : undefined;
for (const [name, key] of [
  ['--sans', 'ui'],
  ['--mono', 'code'],
] as const) {
  const typed = fonts?.[key];
  const stack = fontStack(
    typeof typed === 'string' ? typed.slice(0, 200) : '',
    FONT_FALLBACK[key],
  );
  if (stack) root.style.setProperty(name, stack);
}
const palettes = isRecord(prefs.palettes) ? prefs.palettes : undefined;
const palette = isRecord(palettes?.[mode]) ? palettes[mode] : undefined;
const hex = /^#[0-9a-f]{6}$/i;
const colour = (value: unknown) =>
  typeof value === 'string' && hex.test(value) ? value : undefined;
// A saved palette is always whole; without one, app.css's defaults are the
// default palette's roles already.
if (palette) {
  const background = colour(palette.background);
  const foreground = colour(palette.foreground);
  const accent = colour(palette.accent);
  if (background && foreground && accent) {
    const contrast =
      typeof palette.contrast === 'number'
        ? palette.contrast
        : mode === 'dark'
          ? 50
          : 45;
    root.style.setProperty('--seed-bg', background);
    root.style.setProperty('--seed-fg', foreground);
    root.style.setProperty('--seed-accent', accent);
    root.style.setProperty('--contrast', String(contrast / 100));
    const roles = themeVariables(
      {
        background,
        foreground,
        accent,
        added: colour(palette.added),
        danger: colour(palette.danger),
        you: colour(palette.you),
        contrast,
      },
      mode,
    );
    for (const [name, value] of Object.entries(roles))
      root.style.setProperty(name, value);
  }
}
