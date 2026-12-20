// helpers the documentation pages share
import { icons } from '../src/lib/ui/foundation/icons';

export const esc = (s) =>
  s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
export function highlightHTML(src) {
  return esc(src).replace(
    /(&lt;\/?)([\w-]+)([^&]*?)(\/?&gt;)/g,
    (m, a, tag, attrs, z) =>
      `<span class="tok-c">${a}</span><span class="tok-k">${tag}</span>${attrs.replace(/([\w:-]+)(=)("[^"]*")/g, '<span class="tok-f">$1</span>$2<span class="tok-s">$3</span>')}<span class="tok-c">${z}</span>`,
  );
}
export function codeBlock(
  src,
  { file = 'markup.html', lang = 'html', clip = true } = {},
) {
  const lines = (lang === 'html' ? highlightHTML(src) : esc(src)).split('\n');
  return `<div class="code-block" data-numbers ${clip && lines.length > 14 ? 'data-clipped style="--clip:260px"' : ''}><header><i data-lucide="file-code"></i><span class="file">${file}</span><button class="btn" data-variant="ghost" data-size="sm" data-icon data-wrap-toggle aria-pressed="false" aria-label="wrap lines" data-tip="wrap lines"><i data-lucide="wrap-text"></i></button><button class="btn" data-variant="ghost" data-size="sm" data-icon data-copy aria-label="copy" data-tip="copy"><i data-lucide="copy"></i></button><span class="sr-only sr-live" aria-live="polite"></span></header><pre><code>${lines.map((l) => `<span class="ln">${l || ' '}</span>`).join('')}</code></pre>${clip && lines.length > 14 ? `<div class="more"><button class="btn" data-size="sm" data-more="show all ${lines.length} lines" aria-expanded="false">show all ${lines.length} lines</button></div>` : ''}</div>`;
}
export const dedent = (s) => {
  const ls = s.replace(/^\n+|\s+$/g, '').split('\n');
  const n = Math.min(
    ...ls.filter((l) => l.trim()).map((l) => l.match(/^ */)[0].length),
  );
  return ls.map((l) => l.slice(n)).join('\n');
};
export const icon = (n) => `<i data-lucide="${n}"></i>`;

// a live example's place in a page's markup: shell.js mounts the page's
// `live[name]`, one of the client's own components, into it
export const live = (name) => `<div data-example="${name}"></div>`;

// ─── icons: the client's catalog (icons.ts), drawn into the guide's own markup ───
const SVG = 'http://www.w3.org/2000/svg';
const NAMED = 'i[data-icon], i[data-lucide]';
const LABELS = ['aria-label', 'aria-labelledby', 'title'];
const PLACEHOLDER =
  '<rect x="4" y="4" width="16" height="16" rx="3" stroke-dasharray="2 2.6"/><path d="M10 10C10 8.3 14 8.3 14 10C14 11.4 12 11.5 12 13.2"/><path d="M12 16h.01"/>';

// Draws one icon as an svg element; attrs are copied onto it and class is appended to "icon".
function createIcon(name, attrs, body = icons[name]) {
  const svg = document.createElementNS(SVG, 'svg');
  const base = {
    width: '24',
    height: '24',
    viewBox: '0 0 24 24',
    fill: 'none',
    stroke: 'currentColor',
    'stroke-width': '1.75',
    'stroke-linecap': 'round',
    'stroke-linejoin': 'round',
  };
  for (const [k, v] of Object.entries(base)) svg.setAttribute(k, v);
  if (!LABELS.some((k) => k in attrs)) svg.setAttribute('aria-hidden', 'true');
  for (const [k, v] of Object.entries(attrs))
    if (k !== 'class') svg.setAttribute(k, v);
  svg.setAttribute(
    'class',
    ['icon', ...String(attrs.class || '').split(/\s+/)]
      .filter(Boolean)
      .join(' '),
  );
  svg.innerHTML = body;
  return svg;
}

// An icon the set doesn't draw yet: a dashed square with a question mark, so
// the gap shows instead of a blank, named in its title.
function placeholder(name, attrs) {
  const svg = createIcon(name, { ...attrs, 'data-missing': name }, PLACEHOLDER);
  svg.insertAdjacentHTML('afterbegin', `<title>missing icon: ${name}</title>`);
  svg.removeAttribute('aria-hidden');
  return svg;
}

// Replaces every <i data-icon="name"> and <i data-lucide="name"> under nodes
// (default: the document) with its svg, keeping the <i>'s attributes and
// classes. A drop-in for lucide.createIcons({ nodes }).
export function createIcons({ nodes } = {}) {
  const roots =
    nodes == null
      ? [document]
      : typeof nodes.length === 'number'
        ? Array.from(nodes)
        : [nodes];
  for (const root of roots) {
    if (!root) continue;
    const found = root.matches?.(NAMED) ? [root] : [];
    found.push(...root.querySelectorAll(NAMED));
    for (const el of found) {
      const name =
        el.getAttribute('data-icon') || el.getAttribute('data-lucide');
      const attrs = Object.fromEntries(
        Array.from(el.attributes, (a) => [a.name, a.value]),
      );
      el.replaceWith(
        name in icons ? createIcon(name, attrs) : placeholder(name, attrs),
      );
    }
  }
}
window.lucide = { createIcons };
