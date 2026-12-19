import { defineConfig, fontProviders } from 'astro/config';
import docs from './src/docs/integration.mjs';

export default defineConfig({
  // docs/readme.md is served at /docs/ and docs/web.md at /docs/web.html.
  build: { format: 'preserve' },
  integrations: [docs()],
  prefetch: { prefetchAll: true },
  fonts: [
    {
      provider: fontProviders.google(),
      name: 'Hanken Grotesk',
      cssVariable: '--font-hanken',
      weights: [400, 500, 600],
      styles: ['normal'],
      subsets: ['latin'],
      fallbacks: ['system-ui', 'sans-serif'],
    },
  ],
  vite: {
    // Scripts stay in their own hashed files, shared by every page, rather than inlined into each.
    build: { assetsInlineLimit: 0 },
    // The docs and their screenshots live outside site/.
    server: { fs: { allow: ['..'] } },
  },
});
