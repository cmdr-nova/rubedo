import { deriveTheme, applyTheme } from './theme.js';

// ─── theme: presets, mode, contrast, text size; remembered on this device ───
// the client's seasons (prefs.svelte.ts): madoromi's iroshizuku inks, by day and by night
export const presets = {
  haru: {
    name: '春 haru',
    light: { bg: '#f6eff8', fg: '#584a5c', accent: '#6928bd' },
    dark: { bg: '#241c26', fg: '#e1d1e7', accent: '#ddb3ff' },
  },
  natsu: {
    name: '夏 natsu',
    light: { bg: '#e9f4f8', fg: '#3b545e', accent: '#6526b9' },
    dark: { bg: '#132227', fg: '#c0dde8', accent: '#aea8ff' },
  },
  aki: {
    name: '秋 aki',
    light: { bg: '#f8f0e9', fg: '#5d4c3c', accent: '#581ca7' },
    dark: { bg: '#271d14', fg: '#e8d3c1', accent: '#d3a1ff' },
  },
  fuyu: {
    name: '冬 fuyu',
    light: { bg: '#f0f1f8', fg: '#4a4e63', accent: '#5e21b0' },
    dark: { bg: '#1c1e2a', fg: '#d2d6eb', accent: '#bbb8ff' },
  },
};
const saved = JSON.parse(localStorage.getItem('ds-theme') || '{}');
export const theme = {
  preset:
    saved.preset in presets || saved.preset === 'custom'
      ? saved.preset
      : 'haru',
  mode:
    saved.mode ||
    (matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'),
  contrast: saved.contrast ?? 45,
  text: saved.text ?? 13,
  custom: saved.custom || {
    light: { ...presets.haru.light },
    dark: { ...presets.haru.dark },
  },
};
export function seeds(mode = theme.mode) {
  return theme.preset === 'custom'
    ? theme.custom[mode]
    : presets[theme.preset][mode];
}
export function applyCurrent() {
  const root = document.documentElement;
  root.dataset.theme = theme.mode;
  const t = deriveTheme({
    ...seeds(),
    contrast: theme.contrast / 100,
    mode: theme.mode,
  });
  applyTheme(root, t);
  root.style.setProperty('--ui-scale', theme.text / 13);
  localStorage.setItem('ds-theme', JSON.stringify(theme));
  document.dispatchEvent(new CustomEvent('themechange', { detail: t }));
  return t;
}
