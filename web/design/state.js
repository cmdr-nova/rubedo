import { flushSync } from 'svelte';
import { prefs, SEASONS } from '../src/lib/ui/prefs.svelte';
import { themeVariables } from '../src/lib/ui/foundation/theme';

// ─── theme: the client's own preferences (prefs.svelte.ts), which paint <html> ───
// The guide reads and writes them as the settings pane does, so they carry to
// any client this browser opens on the same host.
const seedsOf = (p) => ({
  bg: p.background,
  fg: p.foreground,
  accent: p.accent,
});
const FIELDS = { bg: 'background', fg: 'foreground', accent: 'accent' };

export const presets = Object.fromEntries(
  SEASONS.map((s) => [
    s.id,
    {
      name: `${s.kanji} ${s.id}`,
      light: seedsOf(s.light),
      dark: seedsOf(s.dark),
    },
  ]),
);

const palette = () => prefs.palettes[prefs.resolved];
export const theme = {
  get mode() {
    return prefs.resolved;
  },
  set mode(mode) {
    prefs.theme = mode;
  },
  /** The season whose seeds the palette holds, or 'custom'. */
  get preset() {
    const p = palette();
    const season = SEASONS.find(
      (s) =>
        s[prefs.resolved].background === p.background &&
        s[prefs.resolved].foreground === p.foreground &&
        s[prefs.resolved].accent === p.accent,
    );
    return season?.id ?? 'custom';
  },
  set preset(id) {
    if (id in presets) prefs.season(id);
  },
  get contrast() {
    return palette().contrast;
  },
  set contrast(value) {
    palette().contrast = value;
  },
  get text() {
    return prefs.text.ui;
  },
  set text(value) {
    prefs.text = { ...prefs.text, ui: value };
  },
};

export const seeds = (mode = prefs.resolved) => seedsOf(prefs.palettes[mode]);

/** Sets one seed of the palette in use: bg, fg or accent. */
export function setSeed(key, value) {
  palette()[FIELDS[key]] = value;
}

/** Back to the default palette for the mode in use. */
export const resetPalette = () => prefs.reset(prefs.resolved);

// The roles the theme engine solved for the palette in use, keyed as the
// colour page reads them (--accent-soft as accentSoft).
function roles() {
  const vars = themeVariables(palette(), prefs.resolved);
  const t = Object.fromEntries(
    Object.entries(vars).map(([k, v]) => [
      k.slice(2).replace(/-(\w)/g, (_, c) => c.toUpperCase()),
      v,
    ]),
  );
  return { ...t, accentText: t.accent, info: t.accent, infoSoft: t.accentSoft };
}

/** Paints the preferences now and tells the pages; returns the roles. */
export function applyCurrent() {
  flushSync();
  const t = roles();
  document.dispatchEvent(new CustomEvent('themechange', { detail: t }));
  return t;
}
