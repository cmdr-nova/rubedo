// Serves web/dist the way a static host does, with the rules in its _headers
// file. Shared by the checks in this folder.
import { readFileSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { extname, join, normalize } from 'node:path';

export const dist = join(import.meta.dirname, '../../../web/dist');

const rules = [];
for (const line of readFileSync(join(dist, '_headers'), 'utf8').split('\n')) {
  if (!line.trim()) continue;
  if (!/^\s/.test(line)) rules.push({ path: line.trim(), headers: [] });
  else {
    // `! Name` drops a header that a wider pattern set.
    const [, dropped] = /^\s+! (\S+)$/.exec(line) ?? [];
    const [, name, value] = /^\s+([^:!]+):\s*(.*)$/.exec(line) ?? [];
    rules.at(-1).headers.push(dropped ? [dropped, null] : [name, value]);
  }
}

/** The response headers the site sends for a path. */
export function headersFor(pathname) {
  const merged = new Map();
  for (const { path, headers } of rules) {
    const matches = path.endsWith('*')
      ? pathname.startsWith(path.slice(0, -1))
      : pathname === path;
    if (!matches) continue;
    for (const [name, value] of headers)
      if (value === null) merged.delete(name.toLowerCase());
      else merged.set(name.toLowerCase(), value);
  }
  return merged;
}

const types = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript',
  '.css': 'text/css',
  '.wasm': 'application/wasm',
  '.json': 'application/json',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
};

/** A server for the built site. `extra` answers a request first when it returns true. */
export async function serveSite(extra = () => false) {
  const server = createServer((req, res) => {
    const { pathname } = new URL(req.url, 'http://site.invalid');
    for (const [name, value] of headersFor(pathname))
      res.setHeader(name, value);
    if (extra(req, res, pathname)) return;
    const file = normalize(
      join(dist, pathname === '/' ? 'index.html' : pathname),
    );
    try {
      if (!file.startsWith(dist) || !statSync(file).isFile()) throw new Error();
      res
        .writeHead(200, {
          'content-type': types[extname(file)] ?? 'application/octet-stream',
        })
        .end(readFileSync(file));
    } catch {
      res.writeHead(404).end();
    }
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return { server, origin: `http://127.0.0.1:${server.address().port}` };
}
