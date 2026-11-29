// Custom font stacks. prefs.svelte.ts applies them as --sans and --mono, and
// index.html's startup script writes the same stacks before the first paint,
// so the pairing screens use them too (web/scripts/fonts.test.mjs).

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

export const FONT_FALLBACK = {
  ui: "ui-sans-serif, system-ui, -apple-system, 'Segoe UI', sans-serif",
  code: "ui-monospace, 'SF Mono', Menlo, Consolas, monospace",
};
