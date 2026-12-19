import { deriveTheme, applyTheme } from './theme.js';

// ─── theme: presets, mode, contrast, text size; remembered on this device ───
export const presets = {
  spring: {
    name: 'spring',
    light: { bg: '#f6eff8', fg: '#584a5c', accent: '#6928bd' },
    dark: { bg: '#241c26', fg: '#e1d1e7', accent: '#ddb3ff' },
  },
  slate: {
    name: 'slate',
    light: { bg: '#f4f5f7', fg: '#3d4452', accent: '#3a6ad6' },
    dark: { bg: '#1b1e24', fg: '#d6dbe4', accent: '#8fb4ff' },
  },
  matcha: {
    name: 'matcha',
    light: { bg: '#f1f4ea', fg: '#3d4636', accent: '#5b8a2a' },
    dark: { bg: '#1b2019', fg: '#dae3d1', accent: '#b6d67c' },
  },
  ember: {
    name: 'ember',
    light: { bg: '#f8f1ec', fg: '#4d3f38', accent: '#c24e28' },
    dark: { bg: '#1d1816', fg: '#ecdfd6', accent: '#ff9a6b' },
  },
  ink: {
    name: 'ink',
    light: { bg: '#ffffff', fg: '#151515', accent: '#1d4fd8' },
    dark: { bg: '#050505', fg: '#f2f2f2', accent: '#9cc0ff' },
  },
};
const saved = JSON.parse(localStorage.getItem('ds-theme') || '{}');
export const theme = {
  preset: saved.preset || 'spring',
  mode:
    saved.mode ||
    (matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'),
  contrast: saved.contrast ?? 45,
  text: saved.text ?? 13,
  custom: saved.custom || {
    light: { ...presets.spring.light },
    dark: { ...presets.spring.dark },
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
