// Bunny Fonts' catalogue as data: its family list, a search over it, and the
// stylesheets that name a family's files. Pure, so the tests run it in Node;
// font-store.ts does the fetching.

import { type FontCategory, SHIPPED } from './fonts';

/** A family in the Bunny Fonts catalogue; `id` names it in Bunny's URLs. */
export interface CatalogFamily {
  id: string;
  family: string;
  category: FontCategory;
  weights: number[];
  italic: boolean;
}

const CATEGORIES = new Set<string>([
  'sans-serif',
  'monospace',
  'serif',
  'display',
  'handwriting',
]);

/** Bunny's family ids: lowercase words joined by hyphens, which also keeps them safe in a URL. */
export const CATALOG_ID = /^[a-z0-9]+(-[a-z0-9]+)*$/;

/**
 * Catalogue ids from saved preferences, by family name, for the families
 * `used` names; anything else, or an id that isn't Bunny's form, is dropped.
 */
export function readSources(
  value: unknown,
  used: string[],
): Record<string, string> {
  if (typeof value !== 'object' || value === null) return {};
  return Object.fromEntries(
    Object.entries(value).filter(
      ([family, id]) =>
        used.includes(family) &&
        typeof id === 'string' &&
        id.length <= 64 &&
        CATALOG_ID.test(id),
    ),
  );
}

/** The catalogue families the font fields use, with their Bunny ids. */
export function fontsInUse(fonts: {
  ui: string;
  code: string;
  sources: Record<string, string>;
}): { family: string; id: string }[] {
  return [...new Set([fonts.ui, fonts.code])]
    .filter((family) => family && Object.hasOwn(fonts.sources, family))
    .map((family) => ({ family, id: fonts.sources[family] }));
}

/**
 * Bunny's `/list` (an object keyed by family id) as catalogue families,
 * leaving out what albedo ships and anything malformed. Bunny files some
 * monospaced families, Cascadia Code among them, as sans-serif; a family named
 * Mono or Code counts as monospace.
 */
export function readCatalog(list: unknown): CatalogFamily[] {
  if (typeof list !== 'object' || list === null) return [];
  const shipped = new Set(SHIPPED.map((entry) => entry.family.toLowerCase()));
  const families: CatalogFamily[] = [];
  for (const [id, entry] of Object.entries(list)) {
    if (!CATALOG_ID.test(id) || typeof entry !== 'object' || entry === null)
      continue;
    const { familyName, category, weights, styles } = entry as Record<
      string,
      unknown
    >;
    if (
      typeof familyName !== 'string' ||
      !familyName ||
      familyName.length > 100 ||
      /[;{}<>\\"]/.test(familyName) ||
      shipped.has(familyName.toLowerCase())
    )
      continue;
    const named = /\b(Mono|Code)\b/.test(familyName);
    families.push({
      id,
      family: familyName,
      category: named
        ? 'monospace'
        : typeof category === 'string' && CATEGORIES.has(category)
          ? (category as FontCategory)
          : 'sans-serif',
      weights: Array.isArray(weights)
        ? weights.filter((weight): weight is number => Number.isInteger(weight))
        : [400],
      italic: Array.isArray(styles) && styles.includes('italic'),
    });
  }
  return families;
}

// Bunny has no popularity data, so an empty search lists these, in order.
const POPULAR: Record<FontCategory, string[]> = {
  'sans-serif': [
    'roboto',
    'open-sans',
    'lato',
    'montserrat',
    'source-sans-3',
    'nunito-sans',
    'work-sans',
    'dm-sans',
    'manrope',
    'figtree',
    'plus-jakarta-sans',
    'outfit',
    'public-sans',
    'rubik',
    'noto-sans',
    'lexend',
    'karla',
    'mulish',
    'space-grotesk',
    'red-hat-text',
    'instrument-sans',
    'onest',
    'schibsted-grotesk',
    'albert-sans',
    'be-vietnam-pro',
    'sora',
    'urbanist',
    'fira-sans',
    'pt-sans',
    'barlow',
  ],
  monospace: [
    'fira-code',
    'cascadia-code',
    'source-code-pro',
    'roboto-mono',
    'ubuntu-mono',
    'space-mono',
    'dm-mono',
    'red-hat-mono',
    'inconsolata',
    'atkinson-hyperlegible-mono',
    'martian-mono',
    'victor-mono',
    'azeret-mono',
    'spline-sans-mono',
    'fira-mono',
    'noto-sans-mono',
    'sometype-mono',
    'reddit-mono',
    'overpass-mono',
    'cousine',
    'anonymous-pro',
    'b612-mono',
    'courier-prime',
    'chivo-mono',
    'kode-mono',
    'sono',
    'm-plus-1-code',
    'share-tech-mono',
    'pt-mono',
    'xanh-mono',
  ],
  serif: [
    'source-serif-4',
    'merriweather',
    'lora',
    'eb-garamond',
    'crimson-pro',
    'libre-baskerville',
    'playfair-display',
    'newsreader',
    'literata',
    'fraunces',
    'ibm-plex-serif',
    'noto-serif',
    'pt-serif',
    'spectral',
    'bitter',
    'instrument-serif',
    'gelasio',
    'cormorant-garamond',
    'alegreya',
    'zilla-slab',
  ],
  display: [
    'bricolage-grotesque',
    'syne',
    'unbounded',
    'righteous',
    'bebas-neue',
    'archivo-black',
    'dela-gothic-one',
    'abril-fatface',
    'lobster',
  ],
  handwriting: [
    'caveat',
    'kalam',
    'patrick-hand',
    'indie-flower',
    'shadows-into-light',
    'dancing-script',
    'pacifico',
    'homemade-apple',
    'gochi-hand',
    'architects-daughter',
  ],
};

/**
 * Up to `limit` families for a search, best first: the whole name, then
 * names starting with the query, then a word starting with it, then any
 * match. An empty query lists the popular families of the category, or of
 * sans-serif, monospace and serif without one.
 */
export function searchCatalog(
  families: CatalogFamily[],
  query: string,
  category?: FontCategory,
  limit = 30,
): CatalogFamily[] {
  const pool = category
    ? families.filter((entry) => entry.category === category)
    : families;
  const wanted = query.trim().toLowerCase();
  if (!wanted) {
    const byId = new Map(pool.map((entry) => [entry.id, entry]));
    const ids = category
      ? POPULAR[category]
      : POPULAR['sans-serif'].flatMap((id, at) => [
          id,
          POPULAR.monospace[at],
          POPULAR.serif[at],
        ]);
    return ids
      .map((id) => byId.get(id))
      .filter((entry): entry is CatalogFamily => !!entry)
      .slice(0, limit);
  }
  const rank = (name: string) =>
    name === wanted
      ? 0
      : name.startsWith(wanted)
        ? 1
        : name.split(/\s+/).some((word) => word.startsWith(wanted))
          ? 2
          : name.includes(wanted)
            ? 3
            : 4;
  return pool
    .map((entry) => ({ entry, rank: rank(entry.family.toLowerCase()) }))
    .filter(({ rank }) => rank < 4)
    .sort(
      (a, b) => a.rank - b.rank || a.entry.family.localeCompare(b.entry.family),
    )
    .slice(0, limit)
    .map(({ entry }) => entry);
}

/** One face a Bunny stylesheet names: what to register and where its bytes are. */
export interface CatalogFace {
  subset: string;
  style: 'normal' | 'italic';
  weight: number;
  unicodeRange: string;
  url: string;
}

/** The subsets albedo keeps of a catalogue family: Latin, and for code, Bunny's symbol and maths sets. */
export const KEPT_SUBSETS = new Set([
  'latin',
  'latin-ext',
  'symbols',
  'symbols2',
  'math',
]);

/** The woff2 faces of a Bunny stylesheet in the kept subsets; a face whose file is not on fonts.bunny.net is dropped. */
export function readCatalogCss(css: string): CatalogFace[] {
  const faces: CatalogFace[] = [];
  for (const match of css.matchAll(
    /\/\*\s*([\w-]+)\s*\*\/\s*@font-face\s*\{([^}]*)\}/g,
  )) {
    const [, subset, body] = match;
    if (!KEPT_SUBSETS.has(subset)) continue;
    const style = /font-style:\s*italic/.test(body) ? 'italic' : 'normal';
    const weight = Number(/font-weight:\s*(\d+)/.exec(body)?.[1] ?? 400);
    const url = /url\((https:\/\/fonts\.bunny\.net\/[^)\s'"]+\.woff2)\)/.exec(
      body,
    )?.[1];
    const unicodeRange =
      /unicode-range:\s*([U+0-9A-Fa-f?,\s-]+);/.exec(body)?.[1].trim() ?? '';
    if (url && Number.isInteger(weight))
      faces.push({ subset, style, weight, unicodeRange, url });
  }
  return faces;
}

/** The stylesheet that names a family's regular, medium and strong faces, and its regular italic. */
export function catalogCssUrl(family: CatalogFamily, preview = false): string {
  const has = (weight: number) => family.weights.includes(weight);
  const nearest = (weight: number) =>
    family.weights.reduce(
      (best, candidate) =>
        Math.abs(candidate - weight) < Math.abs(best - weight)
          ? candidate
          : best,
      family.weights[0] ?? 400,
    );
  const weights = preview
    ? [nearest(400)]
    : [
        ...new Set(
          [400, 500, 600].map((weight) =>
            has(weight) ? weight : nearest(weight),
          ),
        ),
      ];
  const styles = [
    ...weights.map(String),
    ...(family.italic && !preview ? [`${nearest(400)}i`] : []),
  ];
  return `https://fonts.bunny.net/css?family=${family.id}:${styles.join(',')}`;
}
