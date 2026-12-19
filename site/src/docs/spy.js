// Marks the section being read in the right-hand list; the page works the same without it.
const links = [...document.querySelectorAll('.toc a')];
if (links.length) {
  const mark = (id) =>
    links.forEach((a) => a.classList.toggle('on', a.hash === '#' + id));
  mark(links[0].hash.slice(1));
  const watch = new IntersectionObserver(
    (seen) => seen.forEach((e) => e.isIntersecting && mark(e.target.id)),
    { rootMargin: '0px 0px -70% 0px' },
  );
  document.querySelectorAll('h2[id]').forEach((h) => watch.observe(h));
}
