import { existsSync, readFileSync } from 'node:fs';
import type { ClientRequest, IncomingMessage, ServerResponse } from 'node:http';
import { homedir, hostname } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { svelte } from '@sveltejs/vite-plugin-svelte';
import {
  build,
  defineConfig,
  type Plugin,
  type ProxyOptions,
  type Rolldown,
  type UserConfig,
} from 'vite';
import { writeSitePolicy } from './scripts/site-policy.mjs';
import { FRAME_SANDBOX, FRAME_SHELL } from './src/lib/artifact-frame';

// In development the page talks to the running daemon through Vite: the proxy
// reads the daemon's port and token the way the CLI does, so the browser never
// holds the token. `albedo web` does the same in production. The endpoint is
// read once, so restart `npm run dev` after the daemon restarts.
function daemonProxy(
  { port, token }: Endpoint,
  rewrite: (path: string) => string,
  answer?: Record<string, string>,
): ProxyOptions {
  return {
    target: `http://127.0.0.1:${port}`,
    ws: true,
    headers: { authorization: `Bearer ${token}` },
    rewrite,
    configure(proxy) {
      const stripBrowserHeaders = (req: ClientRequest) => {
        req.removeHeader('origin');
        req.removeHeader('cookie');
        req.removeHeader('referer');
      };
      proxy.on('proxyReq', stripBrowserHeaders);
      proxy.on('proxyReqWs', (outgoing, incoming, socket) => {
        if (foreignOrigin(incoming)) {
          outgoing.destroy();
          socket.end(
            'HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n',
          );
          return;
        }
        stripBrowserHeaders(outgoing);
      });
      if (answer)
        proxy.on('proxyRes', (res) => Object.assign(res.headers, answer));
    },
  };
}

// The proxy drops Origin and adds the token, so it checks the origin first, as
// `albedo web` does: a request a browser sent from any page but the dev
// server's own (a sandboxed artifact's is "null") never reaches the daemon.
function foreignOrigin(incoming: IncomingMessage): boolean {
  const origin = incoming.headers.origin;
  return !!origin && origin !== `http://${incoming.headers.host}`;
}

// Refuses an ordinary /api request from a foreign origin before it is proxied;
// Vite stops at a response that has ended. An upgrade has no response here and
// is refused in proxyReqWs. /frame/ is left open as `albedo web` leaves it: an
// artifact's own requests come from its opaque origin, and the key in the path
// is the capability.
function refuseForeignOrigin(
  req: IncomingMessage,
  res: ServerResponse | undefined,
): string | undefined {
  if (!res || !foreignOrigin(req)) return undefined;
  res
    .writeHead(403, { 'content-type': 'text/plain' })
    .end('request is not allowed');
  return req.url;
}

// Artifact pages are sandboxed by the same headers `albedo web` sets on its
// /frame route (extensions/artifacts/README.md), so the client is tried as it ships.
const SANDBOX = `sandbox ${FRAME_SANDBOX}`;
const FRAME_HEADERS = {
  'content-security-policy': SANDBOX,
  'access-control-allow-origin': '*',
  'cross-origin-resource-policy': 'cross-origin',
  'referrer-policy': 'no-referrer',
  'x-content-type-options': 'nosniff',
};

function ownNames(): string[] {
  const name = hostname()
    .toLowerCase()
    .replace(/\.local$/, '');
  return [name, `${name}.local`, '.ts.net'];
}

type Endpoint = { port: number; token: string };

/** The running daemon's port and token, or null with none running (svelte-check loads this config too, in CI). */
function daemonEndpoint(): Endpoint | null {
  const home = process.env.ALBEDO_HOME ?? join(homedir(), '.albedo');
  try {
    return JSON.parse(readFileSync(join(home, 'daemon.json'), 'utf8'));
  } catch {
    return null;
  }
}

// @pierre/diffs can highlight with Shiki's regex or WASM engine or with its
// own WASM highlighter, and reaches every theme each of them ships through
// dynamic imports, so the build would emit them all (about 3 MB). The client
// uses Shiki's regex engine and pierre-dark and pierre-light (DiffView,
// FileView): the rest resolves to modules that throw if anything asks for them.
// Pierre's highlighter is stubbed only for @pierre/diffs: Markdown code blocks
// use their own copy of it (markdown.ts), with two of its themes.
const UNUSED = [
  '@pierre/highlights',
  '@pierre/highlights/themes/loader',
  'shiki/engine/oniguruma',
  'shiki/wasm',
];
const DIFFS = /[/\\]node_modules[/\\]@pierre[/\\]diffs[/\\]/;

const UNAVAILABLE = `const fail = () => { throw new Error('not in this build: see web/vite.config.ts'); };
export const LiveTokenizer = fail, codeToTokens = fail, isSupportedLanguage = fail, registerLanguages = fail, createOnigurumaEngine = fail, themes = {};
export default fail;`;
const PIERRE_THEMES = `import { createThemeCollection } from '@pierre/theming';
const theme = (name, colorScheme, load) => ({
  name,
  colorScheme,
  collection: 'pierre',
  load: async () => {
    const [raw, { normalizeTheme }] = await Promise.all([load(), import('shiki/core')]);
    return normalizeTheme(raw.default ?? raw);
  },
});
export const themes = createThemeCollection({
  themes: [theme('pierre-dark', 'dark', () => import('@pierre/theme/pierre-dark')), theme('pierre-light', 'light', () => import('@pierre/theme/pierre-light'))],
});`;

function trimBundle(): Plugin {
  return {
    name: 'albedo-trim-bundle',
    enforce: 'pre',
    resolveId(id, importer) {
      const markdown =
        id.startsWith('@pierre/highlights') && !DIFFS.test(importer ?? '');
      if (UNUSED.includes(id) && !markdown) return `\0unused:${id}`;
      if (id === '@pierre/theming/themes') return '\0pierre-themes';
    },
    load(id) {
      if (id.startsWith('\0unused:')) return UNAVAILABLE;
      if (id === '\0pierre-themes') return PIERRE_THEMES;
    },
  };
}

/**
 * `entry` and what it imports as one classic script, to write inside a script
 * element.
 */
async function classicScript(entry: string): Promise<string> {
  const built = (await build({
    configFile: false,
    root: fileURLToPath(new URL('.', import.meta.url)),
    publicDir: false,
    logLevel: 'warn',
    build: {
      write: false,
      minify: false,
      target: 'es2022',
      rolldownOptions: {
        input: entry,
        output: { format: 'iife', entryFileNames: 'script.js' },
      },
    },
  })) as Rolldown.RolldownOutput;
  const script = built.output[0].code;
  if (/<\/script|<!--/i.test(script))
    throw new Error(`${entry} would end its script element`);
  return script;
}

// The page's first script (src/first-paint.ts), written inline so it runs
// before the first paint in `albedo web` and on a static host alike. The
// static policy (scripts/site-policy.mjs) and `albedo web` allow it by the
// hash of what is written here.
function firstPaint(): Plugin {
  const entry = fileURLToPath(new URL('./src/first-paint.ts', import.meta.url));
  return {
    name: 'albedo-first-paint',
    transformIndexHtml: {
      order: 'pre',
      async handler(html) {
        const empty = '<script></script>';
        if (html.split(empty).length !== 2)
          throw new Error('index.html needs one empty script for first paint');
        return html.replace(
          empty,
          `<script>\n${await classicScript(entry)}</script>`,
        );
      },
    },
  };
}

// The document a paired browser shows an artifact's page in
// (extensions/artifacts/README.md): artifact-frame/shell.js and its module lexer,
// bundled into one classic script and written inline, at a folder's address.
// A frame inside the page runs the same script from its own text, so the
// page loads nothing else.
function artifactFrame(): Plugin {
  const entry = fileURLToPath(
    new URL('./artifact-frame/shell.js', import.meta.url),
  );
  async function page(): Promise<string> {
    // Written inside a script element, in this page and in a frame's srcdoc.
    const script = await classicScript(entry);
    // The lexer's license travels with its copy.
    const license = readFileSync(
      new URL('./node_modules/es-module-lexer/LICENSE', import.meta.url),
      'utf8',
    );
    if (/--!?>/.test(license))
      throw new Error('the lexer license ends a comment');
    return `<!doctype html>\n<meta charset="utf-8" />\n<title>artifact</title>\n<!-- es-module-lexer\n${license}-->\n<script>\n${script}</script>\n`;
  }
  return {
    name: 'albedo-artifact-frame',
    async generateBundle() {
      this.emitFile({
        type: 'asset',
        fileName: `${FRAME_SHELL.slice(1)}index.html`,
        source: await page(),
      });
    },
    // `vite --mode site` serves it as the static site does.
    configureServer(server) {
      server.middlewares.use(async (req, res, next) => {
        if (req.url?.split('?')[0] !== FRAME_SHELL) return next();
        try {
          const html = await page();
          res.setHeader('content-type', 'text/html; charset=utf-8');
          res.setHeader(
            'content-security-policy',
            `${SANDBOX}; frame-ancestors 'self'`,
          );
          res.end(html);
        } catch (error) {
          next(error);
        }
      });
    },
  };
}

// Every build carries its content policy and _headers (scripts/site-policy.mjs),
// written into the directory this build wrote.
function sitePolicy(): Plugin {
  let directory = '';
  return {
    name: 'albedo-site-policy',
    apply: 'build',
    configResolved(config) {
      directory = resolve(config.root, config.build.outDir);
    },
    async writeBundle() {
      await writeSitePolicy(directory);
    },
  };
}

// The dev server stands in for `albedo web`, which marks the page it serves
// (web/src/lib/mode.ts).
function gatewayPage(): Plugin {
  const mark = (html: string) =>
    html.replace(
      '<meta charset="utf-8" />',
      '<meta charset="utf-8" />\n    <meta name="albedo-gateway" content="1" />',
    );
  return {
    name: 'albedo-gateway-page',
    transformIndexHtml: mark,
    // `vite preview` serves the built page as it is, so mark it on the way out.
    configurePreviewServer(server) {
      server.middlewares.use((req, res, next) => {
        const path = req.url?.split('?')[0];
        if (req.method !== 'GET' || (path !== '/' && path !== '/index.html'))
          return next();
        try {
          const page = readFileSync(
            join(server.config.build.outDir, 'index.html'),
            'utf8',
          );
          res.setHeader('content-type', 'text/html; charset=utf-8');
          res.setHeader('cache-control', 'no-cache');
          res.end(mark(page));
        } catch {
          next();
        }
      });
    },
  };
}

// The design guide (web/design): its own page, built from the client's parts
// and styles with fixture data, to a folder that opens from any static host.
function designGuide(): UserConfig {
  return {
    root: fileURLToPath(new URL('./design', import.meta.url)),
    base: './',
    plugins: [trimBundle(), svelte(), firstPaint()],
    resolve: {
      alias: {
        '#albedo-iroh-web': fileURLToPath(
          new URL('./src/lib/iroh-unavailable.ts', import.meta.url),
        ),
      },
    },
    build: {
      target: 'es2022',
      outDir: fileURLToPath(new URL('./dist-design', import.meta.url)),
      emptyOutDir: true,
      reportCompressedSize: false,
    },
  };
}

// Only the dev server talks to a daemon, so a build (in the Nix sandbox, say)
// never needs daemon.json.
export default defineConfig(({ command, mode }) => {
  if (mode === 'design') return designGuide();
  // `vite --mode site` serves the page as a static host would, with no
  // daemon behind it, to work on pairing. A build is the same either way.
  const gateway = command === 'serve' && mode !== 'site';
  const daemon = gateway ? daemonEndpoint() : null;
  // A build without the pairing bindings still serves `albedo web`. Naming a
  // directory makes them required.
  const built = fileURLToPath(
    new URL('../native/iroh/web-dist/albedo_iroh.js', import.meta.url),
  );
  const bindings = process.env.ALBEDO_IROH_WEB
    ? resolve(process.env.ALBEDO_IROH_WEB, 'albedo_iroh.js')
    : existsSync(built)
      ? built
      : fileURLToPath(
          new URL('./src/lib/iroh-unavailable.ts', import.meta.url),
        );
  return {
    plugins: [
      trimBundle(),
      svelte(),
      firstPaint(),
      artifactFrame(),
      sitePolicy(),
      ...(gateway ? [gatewayPage()] : []),
    ],
    resolve: {
      alias: { '#albedo-iroh-web': bindings },
    },
    // Open to the local network, so other devices at home can try the client.
    // Only this machine's own names (and Tailscale's MagicDNS ones) pass as Host:
    // the proxy holds the daemon token, so any name a page could rebind must not.
    server: {
      host: true,
      allowedHosts: ownNames(),
      // `npm run check` writes generated files here; reloading the page for them helps no one.
      watch: { ignored: ['**/.svelte-check/**'] },
      proxy: daemon
        ? {
            '/api': {
              ...daemonProxy(daemon, (path) => path.replace(/^\/api/, '')),
              bypass: refuseForeignOrigin,
            },
            '/frame/': daemonProxy(
              daemon,
              (path) => path.replace(/^\/frame/, '/extensions/artifacts/frame'),
              FRAME_HEADERS,
            ),
          }
        : undefined,
    },
    build: { target: 'es2022', reportCompressedSize: true },
  };
});
