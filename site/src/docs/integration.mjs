// Builds what the pages cannot: the pagefind index over the built docs and the Scalar API
// reference. In dev both are made on request, so search and the reference work there too.
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import * as pagefind from 'pagefind';
import { address, pages, reference } from './nav.mjs';

const apiReference = (root, output) =>
  execFileSync(
    'python3',
    [
      fileURLToPath(new URL('scripts/api-reference.py', root)),
      '--output',
      output,
    ],
    {
      stdio: 'ignore',
    },
  );

/** Indexes `[url, html]` pairs. Writes the index to `outputPath`, or returns its files without one. */
async function searchIndex(documents, outputPath) {
  const { index, errors } = await pagefind.createIndex({
    forceLanguage: 'en',
    includeCharacters: '_',
  });
  if (!index) throw new Error(`pagefind: ${errors.join('; ')}`);
  for (const [url, content] of documents)
    await index.addHTMLFile({ url, content });
  if (outputPath) return index.writeFiles({ outputPath });
  return (await index.getFiles()).files;
}

export default function docs() {
  let root;
  return {
    name: 'albedo-docs',
    hooks: {
      'astro:config:done': ({ config }) => {
        root = new URL('../', config.root);
      },
      'astro:server:setup': ({ server }) => {
        let index;
        server.watcher.on('change', (path) => {
          if (pages.some((page) => path.endsWith(page.file))) index = undefined;
        });
        const scratch = mkdtempSync(join(tmpdir(), 'albedo-docs-'));
        server.middlewares.use(async (request, response, next) => {
          const path = request.url.split('?')[0];
          try {
            if (path === address(reference.out)) {
              apiReference(root, join(scratch, reference.out));
              response.setHeader('content-type', 'text/html');
              return response.end(readFileSync(join(scratch, reference.out)));
            }
            if (!path.startsWith('/docs/pagefind/')) return next();
            const origin = server.resolvedUrls.local[0].replace(/\/$/, '');
            index ??= Promise.all(
              pages.map(async (page) => [
                address(page.out),
                await (await fetch(origin + address(page.out))).text(),
              ]),
            ).then((documents) => searchIndex(documents));
            const file = (await index).find(
              (f) => `/docs/pagefind/${f.path}` === path,
            );
            if (!file) return next();
            response.setHeader(
              'content-type',
              path.endsWith('.js')
                ? 'text/javascript'
                : 'application/octet-stream',
            );
            response.end(Buffer.from(file.content));
          } catch (error) {
            next(error);
          }
        });
      },
      'astro:build:done': async ({ dir }) => {
        const docs = new URL('docs/', dir);
        const built = pages.map((page) => [
          address(page.out),
          readFileSync(new URL(page.out, docs), 'utf8'),
        ]);
        await searchIndex(built, fileURLToPath(new URL('pagefind/', docs)));
        await pagefind.close();
        // The pages load pagefind.js alone; the bundled search interfaces go unused.
        for (const name of readdirSync(new URL('pagefind/', docs)))
          if (/-ui\.|highlight/.test(name))
            rmSync(new URL(`pagefind/${name}`, docs));
        // Astro keeps every screenshot the docs layout can import, shown or not, such as the
        // README's docs/screenshot.png. Drop the originals no page refers to.
        const assets = new URL('_astro/', dir);
        for (const name of readdirSync(assets))
          if (
            name.endsWith('.png') &&
            !built.some(([, content]) => content.includes(name))
          )
            rmSync(new URL(name, assets));
        apiReference(root, fileURLToPath(new URL(reference.out, docs)));
      },
    },
  };
}
