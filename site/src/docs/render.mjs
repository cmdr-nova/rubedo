// Renders one docs page from Markdown with Words, then shapes its HTML for the site: heading
// anchors, links that work off the repository, highlighted code and labelled table cells.
import { existsSync } from 'node:fs';
import { posix } from 'node:path';
import { renderToHtml } from '@pierre/words';
import { createCssVariablesTheme, createHighlighter } from 'shiki';
import { address, base, pages } from './nav.mjs';

const repo = 'https://tangled.org/okami.mom/albedo/blob/main';
const decoder = new TextDecoder();
const entities = {
  '&amp;': '&',
  '&lt;': '<',
  '&gt;': '>',
  '&quot;': '"',
  '&#39;': "'",
};

export const escape = (text) =>
  text.replace(
    /[&<>"]/g,
    (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c],
  );
const unescape = (html) =>
  html.replace(/&(?:amp|lt|gt|quot|#39);/g, (e) => entities[e]);
const text = (html) => unescape(html.replace(/<[^>]+>/g, '')).trim();
// The id test/checks/docs_drift.py expects for a heading.
const slug = (heading) =>
  heading
    .toLowerCase()
    .trim()
    .replace(/[^\p{L}\p{N}\s_-]/gu, '')
    .replace(/\s/g, '-');

// Rewrites a link written for the repository into one that works on the site.
function siteHref(href, currentFile) {
  const [path, hash] = href.split('#');
  if (/^[a-z]+:|^#/.test(href) || !path) return href;
  const resolved = posix.normalize(
    posix.join(posix.dirname(currentFile), path),
  );
  const page = pages.find((p) => p.file === resolved);
  if (page) return address(page.out) + (hash ? `#${hash}` : '');
  if (
    resolved === 'docs/api-reference.html' ||
    resolved === 'docs/openapi.yaml'
  )
    return base + posix.basename(resolved) + (hash ? `#${hash}` : '');
  return `${repo}/${resolved}${hash ? `#${hash}` : ''}`;
}

const highlighter = await createHighlighter({
  themes: [
    createCssVariablesTheme({ name: 'madoromi', variablePrefix: '--shiki-' }),
  ],
  langs: [
    'gleam',
    'python',
    'json',
    'go',
    'sh',
    'yaml',
    'toml',
    'nix',
    'markdown',
  ],
});

function highlight(code, lang) {
  const language = highlighter.getLoadedLanguages().includes(lang)
    ? lang
    : 'text';
  // Shell blocks hold one command per line, each shown after a prompt.
  const shell = {
    pre(node) {
      if (lang === 'sh') this.addClassToHast(node, 'shell');
    },
  };
  return highlighter.codeToHtml(code.replace(/\n$/, ''), {
    lang: language,
    theme: 'madoromi',
    transformers: [shell],
  });
}

// A table shows its column name beside each cell on a phone. Long paths in a cell may wrap
// after a slash, never inside a word.
function table(html) {
  const labels = [...html.matchAll(/<th[^>]*>([\s\S]*?)<\/th>/g)].map((m) =>
    escape(text(m[1])),
  );
  const rows = html.replace(/<tr>([\s\S]*?)<\/tr>/g, (_, cells) => {
    let column = 0;
    return `<tr>${cells.replace(
      /<td([^>]*)>([\s\S]*?)<\/td>/g,
      (_, attributes, cell) => {
        const wrapped = cell.replace(
          /<code>([^<]*)<\/code>/g,
          (_, code) => `<code>${code.replaceAll('/', '/<wbr>')}</code>`,
        );
        return `<td${attributes} data-label="${labels[column++] ?? ''}">${wrapped}</td>`;
      },
    )}</tr>`;
  });
  return `<div class="table">${rows}</div>`;
}

/**
 * Returns the page's HTML, its title, its h2 headings (id and inner HTML), and the screenshots
 * it shows. Each screenshot is left as an `<albedo-shot data-index>` element for the page to fill.
 */
export function render(markdown, currentFile, root) {
  const headings = [];
  const shots = [];
  const seen = new Map();
  let title = '';
  let html = decoder.decode(renderToHtml(markdown));
  html = html.replace(/<h([1-6])>([\s\S]*?)<\/h\1>/g, (_, depth, inner) => {
    if (depth === '1' && !title) {
      title = text(inner);
      return `<h1>${inner}</h1>`;
    }
    const level = Math.max(Number(depth), 2);
    let id = slug(text(inner));
    const count = seen.get(id) ?? 0;
    seen.set(id, count + 1);
    if (count) id += `-${count}`;
    if (level === 2) headings.push({ id, html: inner });
    return `<h${level} id="${id}"><a class="anchor" href="#${id}" aria-hidden="true" data-pagefind-ignore>#</a>${inner}</h${level}>`;
  });
  html = html.replace(/<table>[\s\S]*?<\/table>/g, table);
  html = html.replace(/<a href="([^"]*)"/g, (_, href) => {
    const target = siteHref(unescape(href), currentFile);
    return `<a href="${escape(target)}"${/^https?:/.test(target) ? ' rel="noopener"' : ''}`;
  });
  // A picture beside <name>.png called <name>-light.png is shown on the light page.
  html = html.replace(
    /<img src="([^"]*)" alt="([^"]*)" \/>/g,
    (_, src, alt) => {
      const file = posix.normalize(
        posix.join(posix.dirname(currentFile), unescape(src)),
      );
      const lightFile = file.replace(/\.png$/, '-light.png');
      const light =
        lightFile !== file && existsSync(new URL(lightFile, root))
          ? lightFile
          : null;
      shots.push({ file, light, alt: unescape(alt) });
      return `<albedo-shot data-index="${shots.length - 1}"></albedo-shot>`;
    },
  );
  html = html.replace(
    /<pre><code(?: class="language-([^"]*)")?>([\s\S]*?)<\/code><\/pre>/g,
    (_, lang, code) => highlight(unescape(code), lang),
  );
  return { html, title, headings, shots };
}
