# albedo.sh

The landing page, one static `index.html` with its font (`fonts/`, Paper Mono
under the OFL) and two still images (`assets/`) that stand in for the canvases
when JavaScript is off.

The docs at `/docs/` are built from `docs/` by `build-docs.mjs`
(`npm ci && npm run docs` here; `npm run dev` serves the whole site with vite,
at `/docs/` for the docs, rebuilding and reloading on every edit and showing a
failed build in vite's overlay), which writes `site/docs/` in the landing page's
style: madoromi's winter, following the system's light or dark. `docs-lake.js`
draws the still, dithered lake behind every page. Every page in `docs/` must be
listed in its sidebar, or the build fails. Build them before deploying.

Deploy with `wispctl deploy okami.mom --path site --site albedo --yes`; the
`albedo.sh` domain points at the `albedo` site.
