// Loads the pages nav.mjs lists. In dev it watches those files alone, not the extension
// directories around them, whose build output runs to gigabytes.
import { existsSync, readdirSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { pages } from './nav.mjs';
import { render } from './render.mjs';

/** The doc pages under `root` that nav.mjs does not list. */
function unlisted(root) {
  const docs = readdirSync(new URL('docs/', root))
    .filter((name) => name.endsWith('.md'))
    .map((name) => `docs/${name}`);
  const guides = readdirSync(new URL('extensions/', root), {
    withFileTypes: true,
  })
    .filter(
      (entry) =>
        entry.isDirectory() &&
        existsSync(new URL(`extensions/${entry.name}/guide.md`, root)),
    )
    .map((entry) => `extensions/${entry.name}/guide.md`);
  return [...docs, ...guides].filter(
    (file) => !pages.some((page) => page.file === file),
  );
}

export function docsLoader() {
  return {
    name: 'albedo-docs',
    async load({ config, store, watcher, logger }) {
      const root = new URL('../', config.root);
      const missing = unlisted(root);
      if (missing.length)
        throw new Error(
          `doc pages missing from the sidebar in site/src/docs/nav.mjs: ${missing.join(', ')}`,
        );
      async function sync(page) {
        const markdown = await readFile(new URL(page.file, root), 'utf8');
        const { html, ...data } = render(markdown, page.file, root);
        store.set({
          id: page.out,
          data: { ...page, ...data },
          rendered: { html },
        });
      }
      await Promise.all(pages.map(sync));
      if (!watcher) return;
      const byPath = new Map(
        pages.map((page) => [fileURLToPath(new URL(page.file, root)), page]),
      );
      watcher.add([...byPath.keys()]);
      watcher.on('change', async (path) => {
        const page = byPath.get(path);
        if (!page) return;
        await sync(page);
        logger.info(`reloaded ${page.file}`);
      });
    },
  };
}
