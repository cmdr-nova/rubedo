// What the font picker reads: the families albedo ships, those added from the
// Bunny Fonts catalogue, catalogue search, and adding, removing and previewing
// a family. font-store.ts keeps the bytes; this keeps the state the picker
// shows and the preferences in step.

import { type CatalogFamily, searchCatalog } from './font-catalog';
import {
  addFamily,
  fetchCatalog,
  previewFamily,
  registerStored,
  removeFamily,
  storedFamilies,
} from './font-store';
import {
  type Family,
  type FontCategory,
  FONT_DEFAULTS,
  SHIPPED,
} from './fonts';
import { prefs } from '../prefs.svelte';

export type { CatalogFamily, Family, FontCategory };

function abortError(): DOMException {
  return new DOMException('the search was cancelled', 'AbortError');
}

class FontLibrary {
  readonly shipped: Family[] = SHIPPED;
  readonly defaults = FONT_DEFAULTS;
  /** Families added from the catalogue, newest first, each registered with document.fonts. */
  added = $state<Family[]>([]);
  /** Download progress by family name, 0 to 1; 'error' stays until the family is added again. */
  adding = $state<Record<string, number | 'error'>>({});
  /** Preview faces by family name. */
  previewing = $state<Record<string, 'loading' | 'ready' | 'error'>>({});
  #loaded: Promise<void> | null = null;

  /** Reads the stored families and registers them all, once; the picker calls it when it opens. */
  load(): Promise<void> {
    this.#loaded ??= (async () => {
      const stored = await storedFamilies();
      await registerStored(stored);
      this.added = stored
        .sort((a, b) => b.added - a.added)
        .map(({ family, category }) => ({ family, category }));
    })();
    return this.#loaded;
  }

  /** Catalogue families for a query, at most `limit`; an empty query lists popular ones. The first search fetches Bunny's list. */
  async search(
    query: string,
    opts: {
      category?: FontCategory;
      signal?: AbortSignal;
      limit?: number;
    } = {},
  ): Promise<CatalogFamily[]> {
    if (opts.signal?.aborted) throw abortError();
    const families = await fetchCatalog();
    if (opts.signal?.aborted) throw abortError();
    const added = new Set(this.added.map((entry) => entry.family));
    return searchCatalog(
      families.filter((entry) => !added.has(entry.family)),
      query,
      opts.category,
      opts.limit,
    );
  }

  /** Fetches a catalogue family's regular face so a row can show it; call it for the active and picked rows only. A failed preview is tried again. */
  preview(family: CatalogFamily): void {
    const state = this.previewing[family.family];
    if (state === 'loading' || state === 'ready') return;
    this.previewing[family.family] = 'loading';
    previewFamily(family).then(
      () => (this.previewing[family.family] = 'ready'),
      () => (this.previewing[family.family] = 'error'),
    );
  }

  /** Downloads, keeps and registers a catalogue family, and records its id in the preferences. */
  async add(family: CatalogFamily): Promise<void> {
    this.adding[family.family] = 0;
    try {
      await addFamily(family, (done) => (this.adding[family.family] = done));
    } catch (error) {
      this.adding[family.family] = 'error';
      throw error;
    }
    delete this.adding[family.family];
    this.previewing[family.family] = 'ready';
    this.added = [
      { family: family.family, category: family.category },
      ...this.added.filter((entry) => entry.family !== family.family),
    ];
    prefs.fonts = {
      ...prefs.fonts,
      sources: { ...prefs.fonts.sources, [family.family]: family.id },
    };
  }

  /** Deletes an added family; a field that used it goes back to its default. */
  async remove(family: string): Promise<void> {
    await removeFamily(family);
    delete this.previewing[family];
    this.added = this.added.filter((entry) => entry.family !== family);
    const { [family]: _, ...sources } = prefs.fonts.sources;
    prefs.fonts = {
      ui: prefs.fonts.ui === family ? '' : prefs.fonts.ui,
      code: prefs.fonts.code === family ? '' : prefs.fonts.code,
      sources,
    };
  }
}

export const fontLibrary = new FontLibrary();
