'use strict';
// Which page a path names, and which run record a run path resolves to.
// Pure functions, so report_test.py can check them under node.
((exports) => {
  const RUN_PATH = /^([0-9a-f]{7,40})(-[0-9]+)?$/;
  const RKEY = /^([0-9a-f]{40})(-[0-9]+)?$/;

  // `rest` is the path below the site root: "", "main/", "abc1234/" or "abc1234-2/".
  function parse(rest) {
    const key = rest.replace(/^\/+|\/+$/g, '');
    if (key === '') return { page: 'index' };
    if (key === 'main') return { page: 'main' };
    const match = RUN_PATH.exec(key);
    if (!match) return { page: 'missing', key };
    return { page: 'run', key, prefix: match[1], suffix: match[2] ?? '' };
  }

  const isMain = (r) =>
    r.event === 'push' && ['main', 'refs/heads/main'].includes(r.ref);

  // A run's path segment: the short commit plus the rkey's rerun suffix.
  function pathKey(rkey) {
    const match = RKEY.exec(rkey);
    return match ? match[1].slice(0, 7) + (match[2] ?? '') : rkey;
  }

  // committedAt carries the committer's offset, so compare instants, not text.
  const committed = (r) => Date.parse(r.committedAt);
  const byCommitTime = (a, b) =>
    committed(a) - committed(b) || a.createdAt.localeCompare(b.createdAt);

  const newestFirst = (runs) =>
    [...runs].sort((a, b) => b.createdAt.localeCompare(a.createdAt));

  // The latest main push by commit time; a rerun of one commit wins by createdAt.
  const latestMain = (runs) => runs.filter(isMain).sort(byCommitTime).at(-1);

  // Returns { run } for one match, { ambiguous: [...] } when a short commit
  // names several, and {} for none. `runs` are records with their rkey.
  function resolve(route, runs) {
    if (route.page === 'main') {
      const run = latestMain(runs);
      return run ? { run } : {};
    }
    const matches = runs.filter((r) => {
      const match = RKEY.exec(r.rkey);
      return (
        match &&
        match[1].startsWith(route.prefix) &&
        (match[2] ?? '') === route.suffix
      );
    });
    if (matches.length === 1) return { run: matches[0] };
    return matches.length ? { ambiguous: newestFirst(matches) } : {};
  }

  exports.PerfRoutes = {
    parse,
    resolve,
    pathKey,
    isMain,
    newestFirst,
    byCommitTime,
  };
})(typeof module === 'object' ? module.exports : window);
