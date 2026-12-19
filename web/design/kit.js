// helpers the documentation pages share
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
