// Font stacks and the families albedo knows. prefs.svelte.ts applies the stacks
// as --sans and --mono, and first-paint.ts writes them before the first paint,
// so the pairing screens use them too. Everything here is pure: first-paint.ts
// is written inline into index.html.

const GENERIC = new Set([
  'serif',
  'sans-serif',
  'monospace',
  'cursive',
  'fantasy',
  'system-ui',
  'ui-serif',
  'ui-sans-serif',
  'ui-monospace',
  'ui-rounded',
  'math',
  'emoji',
]);

/** A typed family list as CSS: each name quoted unless it is a generic family; nothing that could end the value. */
export function fontStack(typed: string, fallback: string): string | null {
  const names = typed
    .replace(/[;{}<>\\]/g, '')
    .slice(0, 200)
    .split(',')
    .map((name) => name.trim().replace(/^["']|["']$/g, ''))
    .filter(Boolean);
  if (!names.length) return null;
  return [
    ...names.map((name) =>
      GENERIC.has(name.toLowerCase()) ? name : `"${name.replace(/"/g, '')}"`,
    ),
    fallback,
  ].join(', ');
}

// Paper Mono ships with albedo (fonts.css), so code reads the same on every
// device; the system faces after it draw what it lacks, such as Greek.
export const FONT_FALLBACK = {
  ui: "ui-sans-serif, system-ui, -apple-system, 'Segoe UI', 'Half-width Kana', sans-serif",
  code: "'Paper Mono', ui-monospace, 'SF Mono', Menlo, Consolas, monospace",
};

/** What an empty font field means, by name. */
export const FONT_DEFAULTS = { ui: 'system', code: 'Paper Mono' };

export type FontCategory =
  'sans-serif' | 'monospace' | 'serif' | 'display' | 'handwriting';

export interface Family {
  family: string;
  category: FontCategory;
}

/** The families fonts.css declares, every one ready to draw a sample with. */
export const SHIPPED: Family[] = [
  { family: 'Inter', category: 'sans-serif' },
  { family: 'Hanken Grotesk', category: 'sans-serif' },
  { family: 'IBM Plex Sans', category: 'sans-serif' },
  { family: 'Atkinson Hyperlegible Next', category: 'sans-serif' },
  { family: 'Geist', category: 'sans-serif' },
  { family: 'Paper Mono', category: 'monospace' },
  { family: 'JetBrains Mono', category: 'monospace' },
  { family: 'IBM Plex Mono', category: 'monospace' },
  { family: 'Commit Mono', category: 'monospace' },
  { family: 'Geist Mono', category: 'monospace' },
];
