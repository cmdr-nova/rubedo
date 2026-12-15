#!/usr/bin/env node
// Builds the docs site: pages in docs/ and extensions/*/guide.md become
// site/docs/<name>.html in the albedo.sh style, next to docs.css, docs-lake.js,
// openapi.yaml and the API reference.
import { execFileSync } from 'node:child_process';
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { dirname, join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Marked } from 'marked';
import * as pagefind from 'pagefind';
import { createCssVariablesTheme, createHighlighter } from 'shiki';

const site = dirname(fileURLToPath(import.meta.url));
const root = dirname(site);
const docsDir = join(root, 'docs');
const extensionsDir = join(root, 'extensions');
const out = join(site, 'docs');
const repo = 'https://tangled.org/okami.mom/albedo/blob/main';
// Where the docs are served. The host answers /docs as well as /docs/, and a relative address
// resolves differently under each, so every address the pages carry starts here.
const base = '/docs/';
const address = (name) => (name === 'index.html' ? base : base + name);

// The sidebar, in order. A page in docs/ or extensions/*/guide.md missing here fails the build.
const pages = [
  {
    file: 'docs/readme.md',
    out: 'index.html',
    group: 'guide',
    label: 'overview',
  },
  { file: 'docs/install.md', group: 'guide', label: 'install' },
  { file: 'docs/web.md', group: 'guide', label: 'web client' },
  {
    file: 'extensions/discord/guide.md',
    out: 'discord.html',
    group: 'guide',
    label: 'discord',
  },
  {
    file: 'extensions/macos_messages/guide.md',
    out: 'macos-messages.html',
    group: 'guide',
    label: 'macOS Messages',
  },
  {
    file: 'extensions/photon/guide.md',
    out: 'photon.html',
    group: 'guide',
    label: 'photon',
  },
  {
    file: 'extensions/webhooks/guide.md',
    out: 'webhooks.html',
    group: 'guide',
    label: 'webhooks',
  },
  { file: 'docs/skills.md', group: 'guide', label: 'skills & instructions' },
  {
    file: 'extensions/mcp/guide.md',
    out: 'mcp.html',
    group: 'guide',
    label: 'mcp servers',
  },
  {
    file: 'docs/agents-and-worktrees.md',
    group: 'guide',
    label: 'agents & worktrees',
  },
  { file: 'docs/model-tools.md', group: 'guide', label: 'model tools' },
  {
    file: 'extensions/artifacts/guide.md',
    out: 'artifacts.html',
    group: 'guide',
    label: 'artifacts',
  },
  { file: 'docs/remote-kernels.md', group: 'guide', label: 'remote kernels' },
  {
    file: 'docs/tools-and-environments.md',
    group: 'guide',
    label: 'remote, colab & ui',
  },
  {
    file: 'docs/daemon-lifecycle.md',
    group: 'operate',
    label: 'daemon lifecycle',
  },
  { file: 'docs/home-manager.md', group: 'operate', label: 'home-manager' },
  {
    file: 'docs/extensions.md',
    group: 'contribute',
    label: 'write an extension',
  },
  {
    file: 'docs/extension-api.md',
    group: 'contribute',
    label: 'extension api',
  },
  { file: 'docs/client-api.md', group: 'api', label: 'client api' },
  {
    file: 'docs/http-api-workflows.md',
    group: 'api',
    label: 'http workflows',
  },
  { file: 'docs/http-api-design.md', group: 'api', label: 'http api design' },
  { file: 'docs/http-sessions.md', group: 'api', label: 'http sessions' },
  { file: 'docs/http-streams.md', group: 'api', label: 'http streams' },
  { file: 'docs/http-extensions.md', group: 'api', label: 'http extensions' },
  {
    file: 'docs/http-api-architecture.md',
    group: 'api',
    label: 'api architecture',
  },
  { file: 'docs/contributing-api.md', group: 'api', label: 'change the api' },
  { file: 'docs/api-client.gen.md', group: 'api', label: 'client reference' },
  {
    file: 'docs/api-extension.gen.md',
    group: 'api',
    label: 'extension reference',
  },
  {
    file: 'docs/api-internal-transfer.gen.md',
    group: 'api',
    label: 'transfer reference',
  },
  {
    file: 'docs/api-internal-companion.gen.md',
    group: 'api',
    label: 'companion reference',
  },
].map((page) => ({
  ...page,
  out: page.out ?? posix.basename(page.file).replace(/\.md$/, '.html'),
}));
const reference = { label: 'api reference', out: 'api-reference.html' };

const escape = (text) =>
  text.replace(
    /[&<>"]/g,
    (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c],
  );
const slug = (text) =>
  text
    .toLowerCase()
    .trim()
    .replace(/<[^>]+>/g, '')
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

function render(markdown, currentFile) {
  const headings = [];
  const images = [];
  const seen = new Map();
  const pageDir = posix.dirname(currentFile);
  let title = '';
  const marked = new Marked({
    gfm: true,
    renderer: {
      heading({ tokens, depth, text }) {
        const html = this.parser.parseInline(tokens);
        if (depth === 1 && !title) {
          title = text;
          return `<h1>${html}</h1>\n`;
        }
        const level = Math.max(depth, 2);
        let id = slug(text);
        const count = seen.get(id) ?? 0;
        seen.set(id, count + 1);
        if (count) id += `-${count}`;
        if (level === 2) headings.push({ id, html });
        return `<h${level} id="${id}"><a class="anchor" href="#${id}" aria-hidden="true" data-pagefind-ignore>#</a>${html}</h${level}>\n`;
      },
      code({ text, lang }) {
        const language = highlighter.getLoadedLanguages().includes(lang)
          ? lang
          : 'text';
        // Shell blocks hold one command per line, each shown after a prompt.
        const shell = lang === 'sh' && {
          pre(node) {
            this.addClassToHast(node, 'shell');
          },
        };
        return (
          highlighter.codeToHtml(text, {
            lang: language,
            theme: 'madoromi',
            transformers: shell ? [shell] : [],
          }) + '\n'
        );
      },
      // A picture beside <name>.png called <name>-light.png is shown on the light page.
      image({ href, text }) {
        const relPath = posix.normalize(posix.join(pageDir, href));
        const name = posix.basename(relPath);
        const srcPath = join(root, relPath);
        const lightRel = relPath.replace(/\.png$/, '-light.png');
        const lightName = posix.basename(lightRel);
        const themed = lightRel !== relPath && existsSync(join(root, lightRel));
        images.push(
          { src: srcPath, name },
          ...(themed ? [{ src: join(root, lightRel), name: lightName }] : []),
        );
        const png = readFileSync(srcPath);
        const size = `width="${png.readUInt32BE(16)}" height="${png.readUInt32BE(20)}"`;
        const lit = themed
          ? `<source srcset="${escape(base + lightName)}" media="(prefers-color-scheme: light)">`
          : '';
        // The picture is a link to itself, so a wide screenshot can be read at full size.
        return `<a class="shot" href="${escape(base + name)}"><picture>${lit}<img src="${escape(base + name)}" alt="${escape(text)}" ${size} loading="lazy"></picture></a>`;
      },
      link({ href, title: linkTitle, tokens }) {
        const target = siteHref(href, currentFile);
        const external = /^https?:/.test(target) ? ' rel="noopener"' : '';
        const titled = linkTitle ? ` title="${escape(linkTitle)}"` : '';
        return `<a href="${escape(target)}"${titled}${external}>${this.parser.parseInline(tokens)}</a>`;
      },
      table({ header, rows }) {
        const labels = header.map((cell) => escape(cell.text));
        const head = header
          .map((cell) => `<th>${this.parser.parseInline(cell.tokens)}</th>`)
          .join('');
        // Long paths in a cell may wrap after a slash, never inside a word.
        const cell = (tokens) =>
          this.parser
            .parseInline(tokens)
            .replace(
              /<code>([^<]*)<\/code>/g,
              (_, text) => `<code>${text.replaceAll('/', '/<wbr>')}</code>`,
            );
        const body = rows
          .map(
            (row) =>
              `<tr>${row.map((item, i) => `<td data-label="${labels[i]}">${cell(item.tokens)}</td>`).join('')}</tr>`,
          )
          .join('\n');
        return `<div class="table"><table><thead><tr>${head}</tr></thead><tbody>${body}</tbody></table></div>\n`;
      },
    },
  });
  return { html: marked.parse(markdown), headings, title, images };
}

function nav(current) {
  const groups = [...new Set(pages.map((page) => page.group))];
  const link = (page) =>
    `<a href="${address(page.out)}"${page === current ? ' aria-current="page"' : ''}>${page.label}</a>`;
  const site = groups
    .map(
      (group) =>
        `<p class="grp">${group}</p>\n` +
        pages
          .filter((page) => page.group === group)
          .map(link)
          .join(''),
    )
    .join('\n');
  return {
    site: `${site}<a href="${address(reference.out)}">${reference.label} <i>↗</i></a>`,
    line:
      pages.map(link).join('') +
      `<a href="${address(reference.out)}">${reference.label}</a>`,
  };
}

function toc(headings) {
  if (headings.length < 2) return { aside: '', line: '' };
  const links = headings.map(
    (h) => `<a href="#${h.id}">${h.html.replace(/<\/?a[^>]*>/g, '')}</a>`,
  );
  const sentence =
    links.length === 2
      ? links.join(' and ')
      : `${links.slice(0, -1).join(', ')}, and ${links.at(-1)}`;
  return {
    aside: `<aside class="toc"><p class="grp">on this page</p>${links.join('')}</aside>`,
    line: `<p class="tocline" data-pagefind-ignore>On this page: ${sentence}.</p>`,
  };
}

function pager(index) {
  const [previous, next] = [pages[index - 1], pages[index + 1]];
  if (!previous && !next) return '';
  const part = (word, page) =>
    page
      ? `<span>${word}</span> <a href="${address(page.out)}">${page.label}</a> `
      : '';
  return `<p class="pager" data-pagefind-ignore>${part('Previous', previous)}${part('Next', next)}</p>`;
}

// Search over the pagefind index, shown as text in place of the page while there is a query.
const search = `(()=>{const field=document.querySelector('.search input'),article=document.querySelector('article'),found=document.querySelector('.results');let engine,shown='',timer;
const words=(n,one,many)=>n+' '+(n===1?one:many);
async function show(query){query=query.trim();if(query===shown)return;shown=query;history.replaceState(null,'',query?'?q='+encodeURIComponent(query):location.pathname);
if(!query){article.classList.remove('searching');return}
engine??=await import('${base}pagefind/pagefind.js');const result=await engine.debouncedSearch(query,{},120);if(!result||query!==shown)return;
const pages=await Promise.all(result.results.slice(0,8).map((r)=>r.data()));
found.innerHTML='<p class="count">'+(pages.length?words(result.results.length,'page','pages')+' mention '+query.replace(/[&<>]/g,''):'Nothing mentions '+query.replace(/[&<>]/g,'')+'.')+'</p>'+pages.map((page)=>'<div class="hit"><a class="title" href="'+page.url+'">'+page.meta.title+'</a>'+(page.sub_results.length?page.sub_results.slice(0,3).map((s)=>'<a class="part" href="'+s.url+'">'+(s.title===page.meta.title?'':'<span>'+s.title+'</span>')+s.excerpt+'</a>').join(''):'<p class="part">'+page.excerpt+'</p>')+'</div>').join('');
article.classList.add('searching')}
field.addEventListener('input',()=>show(field.value));
field.addEventListener('keydown',(e)=>{if(e.key==='Escape'){field.value='';show('');field.blur()}});
addEventListener('keydown',(e)=>{if(e.key==='/'&&document.activeElement!==field){e.preventDefault();field.focus()}});
const q=new URLSearchParams(location.search).get('q');if(q){field.value=q;show(q)}})()`;

// Marks the section being read in the right-hand list; the page works the same without it.
const spy = `const links=[...document.querySelectorAll('.toc a')];if(links.length){const mark=(id)=>links.forEach((a)=>a.classList.toggle('on',a.hash==='#'+id));mark(links[0].hash.slice(1));const watch=new IntersectionObserver((seen)=>seen.forEach((e)=>e.isIntersecting&&mark(e.target.id)),{rootMargin:'0px 0px -70% 0px'});document.querySelectorAll('h2[id]').forEach((h)=>watch.observe(h))}`;
function page(entry, index, copiedImages) {
  const { html, headings, title, images } = render(
    readFileSync(join(root, entry.file), 'utf8'),
    entry.file,
  );
  for (const image of images) {
    const existing = copiedImages.get(image.name);
    if (existing && existing !== image.src)
      throw new Error(
        `image name collision for ${image.name}: ${existing} and ${image.src}`,
      );
    if (!existing) {
      copyFileSync(image.src, join(out, image.name));
      copiedImages.set(image.name, image.src);
    }
  }
  const links = nav(entry);
  const contents = toc(headings);
  const body = html.replace(
    /(<\/h1>\n(?:<p>[\s\S]*?<\/p>\n)?)/,
    `$1${contents.line}\n`,
  );
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${escape(title)} · albedo docs</title>
<meta name="theme-color" content="#1c1e2a">
<link rel="icon" type="image/png" sizes="180x180" href="/apple-touch-icon.png">
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
<link rel="preconnect" href="https://fonts.googleapis.com"><link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Hanken+Grotesk:wght@400;500;600&display=swap" rel="stylesheet">
<link rel="stylesheet" href="${base}docs.css">
<script>document.documentElement.classList.add('js')</script>
</head><body>
<div class="page">
<header class="top"><p class="mark"><a href="/">albedo</a> <a href="${base}">docs</a></p><nav class="navline">${links.line}</nav><label class="search"><input type="search" placeholder="search" aria-label="search the docs" autocomplete="off" spellcheck="false"><kbd>/</kbd></label></header>
<nav class="site" aria-label="docs">${links.site}</nav>
<article data-pagefind-body data-page="${escape(entry.file)}">
<div class="results" aria-live="polite" data-pagefind-ignore></div>
${body}${pager(index)}
</article>
${contents.aside}
</div>
<script>${spy}</script>
<script>${search}</script>
<script src="${base}docs-lake.js" defer></script>
</body></html>
`;
}

/** Writes every page, the search index, docs.css, docs-lake.js, openapi.yaml and the API reference into site/docs. */
export async function build() {
  const docsPages = readdirSync(docsDir)
    .filter((name) => name.endsWith('.md'))
    .map((name) => `docs/${name}`);
  const extPages = readdirSync(extensionsDir, { withFileTypes: true })
    .filter(
      (entry) =>
        entry.isDirectory() &&
        existsSync(join(extensionsDir, entry.name, 'guide.md')),
    )
    .map((entry) => `extensions/${entry.name}/guide.md`);
  const unlisted = [...docsPages, ...extPages].filter(
    (file) => !pages.some((page) => page.file === file),
  );
  if (unlisted.length)
    throw new Error(
      `doc pages missing from the sidebar in build-docs.mjs: ${unlisted.join(', ')}`,
    );
  rmSync(out, { recursive: true, force: true });
  mkdirSync(out, { recursive: true });
  const { index, errors } = await pagefind.createIndex({
    forceLanguage: 'en',
    includeCharacters: '_',
  });
  if (!index) throw new Error(`pagefind: ${errors.join('; ')}`);
  const copiedImages = new Map();
  for (const [position, entry] of pages.entries()) {
    const html = page(entry, position, copiedImages);
    writeFileSync(join(out, entry.out), html);
    await index.addHTMLFile({ url: `/${entry.out}`, content: html });
  }
  await index.writeFiles({ outputPath: join(out, 'pagefind') });
  await pagefind.close();
  copyFileSync(join(site, 'docs.css'), join(out, 'docs.css'));
  copyFileSync(join(site, 'docs-lake.js'), join(out, 'docs-lake.js'));
  copyFileSync(join(docsDir, 'openapi.yaml'), join(out, 'openapi.yaml'));
  execFileSync(
    'python3',
    [
      join(root, 'scripts', 'api-reference.py'),
      '--output',
      join(out, reference.out),
    ],
    { stdio: 'inherit' },
  );
  console.log(
    `built ${pages.length} pages, their search index and the API reference into ${out}`,
  );
}

if (process.argv[1] === fileURLToPath(import.meta.url)) await build();
