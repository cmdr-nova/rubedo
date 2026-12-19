// Search over the pagefind index, shown as text in place of the page while there is a query.
const field = document.querySelector('.search input');
const article = document.querySelector('article');
const found = document.querySelector('.results');
// Built after the pages, so it is loaded by address rather than bundled.
const index = '/docs/pagefind/pagefind.js';
let engine;
let shown = '';

const words = (n, one, many) => n + ' ' + (n === 1 ? one : many);
const clean = (query) => query.replace(/[&<>]/g, '');

function hit(page) {
  const parts = page.sub_results.length
    ? page.sub_results
        .slice(0, 3)
        .map(
          (s) =>
            '<a class="part" href="' +
            s.url +
            '">' +
            (s.title === page.meta.title
              ? ''
              : '<span>' + s.title + '</span>') +
            s.excerpt +
            '</a>',
        )
        .join('')
    : '<p class="part">' + page.excerpt + '</p>';
  return (
    '<div class="hit"><a class="title" href="' +
    page.url +
    '">' +
    page.meta.title +
    '</a>' +
    parts +
    '</div>'
  );
}

async function show(query) {
  query = query.trim();
  if (query === shown) return;
  shown = query;
  history.replaceState(
    null,
    '',
    query ? '?q=' + encodeURIComponent(query) : location.pathname,
  );
  if (!query) {
    article.classList.remove('searching');
    return;
  }
  engine ??= await import(/* @vite-ignore */ index);
  const result = await engine.debouncedSearch(query, {}, 120);
  if (!result || query !== shown) return;
  const pages = await Promise.all(
    result.results.slice(0, 8).map((r) => r.data()),
  );
  const count = pages.length
    ? words(result.results.length, 'page', 'pages') + ' mention ' + clean(query)
    : 'Nothing mentions ' + clean(query) + '.';
  found.innerHTML =
    '<p class="count">' + count + '</p>' + pages.map(hit).join('');
  article.classList.add('searching');
}

field.addEventListener('input', () => show(field.value));
field.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') {
    field.value = '';
    show('');
    field.blur();
  }
});
addEventListener('keydown', (e) => {
  if (e.key === '/' && document.activeElement !== field) {
    e.preventDefault();
    field.focus();
  }
});
const q = new URLSearchParams(location.search).get('q');
if (q) {
  field.value = q;
  show(q);
}
