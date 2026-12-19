// Fonts added from the Bunny Fonts catalogue (fonts.bunny.net, an open mirror
// of Google Fonts): their bytes in IndexedDB, registered with document.fonts
// as binary FontFaces, so font-src stays 'self' data: and only connect-src
// names Bunny. Nothing here reaches Bunny until something asks: a search,
// a preview or an add from the font picker, or the restore of a family the
// saved preferences use and this origin has not stored (each `albedo web`
// port is an origin of its own; the preference cookie is shared).

import {
  type CatalogFace,
  type CatalogFamily,
  catalogCssUrl,
  readCatalog,
  readCatalogCss,
} from './font-catalog';

/** A family as kept: its faces' bytes and where they came from. */
export interface StoredFamily extends CatalogFamily {
  source: 'bunny';
  added: number;
  faces: (Omit<CatalogFace, 'url'> & { bytes: ArrayBuffer })[];
}

const DATABASE = 'albedo-fonts';
const FAMILIES = 'families';
// Bunny's latin faces are tens of kilobytes; these bound what a family may cost.
const MOST_FACE_BYTES = 2 * 1024 * 1024;
const MOST_FAMILY_BYTES = 12 * 1024 * 1024;

let opening: Promise<IDBDatabase> | null = null;

function database(): Promise<IDBDatabase> {
  opening ??= new Promise<IDBDatabase>((resolve, reject) => {
    const request = indexedDB.open(DATABASE, 1);
    request.onupgradeneeded = () =>
      request.result.createObjectStore(FAMILIES, { keyPath: 'family' });
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  }).catch((error: unknown) => {
    opening = null;
    throw error;
  });
  return opening;
}

async function transact<T>(
  mode: IDBTransactionMode,
  work: (store: IDBObjectStore) => IDBRequest<T>,
): Promise<T> {
  const db = await database();
  return new Promise<T>((resolve, reject) => {
    const transaction = db.transaction(FAMILIES, mode);
    const request = work(transaction.objectStore(FAMILIES));
    transaction.oncomplete = () => resolve(request.result);
    transaction.onerror = () => reject(transaction.error);
    transaction.onabort = () => reject(transaction.error);
  });
}

/** Every stored family, or none where IndexedDB is unavailable. */
export async function storedFamilies(): Promise<StoredFamily[]> {
  try {
    return (await transact('readonly', (store) =>
      store.getAll(),
    )) as StoredFamily[];
  } catch {
    return [];
  }
}

function storeFamily(family: StoredFamily): Promise<IDBValidKey> {
  return transact('readwrite', (store) => store.put(family));
}

function forgetFamily(family: string): Promise<undefined> {
  return transact('readwrite', (store) => store.delete(family));
}

// The FontFaces each family has in document.fonts, to take them out again.
const registered = new Map<string, FontFace[]>();
// Families whose stored faces are registered, as opposed to a preview's one face.
const full = new Set<string>();
// Each previewed family's pending or finished preview, by family name.
const previews = new Map<string, Promise<void>>();

/** Adds faces to document.fonts under the family's name; a face the browser can't read is left out. */
async function register(
  family: string,
  faces: StoredFamily['faces'],
): Promise<void> {
  const loaded = await Promise.all(
    faces.map(async (face) => {
      const font = new FontFace(family, face.bytes, {
        style: face.style,
        weight: String(face.weight),
        ...(face.unicodeRange ? { unicodeRange: face.unicodeRange } : {}),
      });
      try {
        await font.load();
        return font;
      } catch {
        return null;
      }
    }),
  );
  const fonts = loaded.filter((font): font is FontFace => !!font);
  for (const font of fonts) document.fonts.add(font);
  registered.set(family, [...(registered.get(family) ?? []), ...fonts]);
}

function unregister(family: string) {
  for (const font of registered.get(family) ?? []) document.fonts.delete(font);
  registered.delete(family);
}

/** Registers stored families not registered yet; `only` limits it to those names. */
export async function registerStored(
  stored: StoredFamily[],
  only?: Set<string>,
): Promise<void> {
  await Promise.all(
    stored
      .filter(
        (entry) => !full.has(entry.family) && (!only || only.has(entry.family)),
      )
      .map(async (entry) => {
        full.add(entry.family);
        await register(entry.family, entry.faces);
      }),
  );
}

async function fetchChecked(
  url: string,
  signal?: AbortSignal,
): Promise<Response> {
  let response: Response;
  try {
    response = await fetch(url, {
      signal,
      credentials: 'omit',
      referrerPolicy: 'no-referrer',
    });
  } catch (error) {
    if (signal?.aborted) throw error;
    throw new Error("couldn't reach fonts.bunny.net");
  }
  if (!response.ok)
    throw new Error(`fonts.bunny.net answered ${response.status}`);
  return response;
}

async function fetchBytes(
  url: string,
  signal?: AbortSignal,
): Promise<ArrayBuffer> {
  const bytes = await (await fetchChecked(url, signal)).arrayBuffer();
  if (bytes.byteLength > MOST_FACE_BYTES)
    throw new Error('a face of this family is too large');
  return bytes;
}

let catalog: Promise<CatalogFamily[]> | null = null;

/** Bunny's whole catalogue, fetched once for the page's life (about 0.5 MB). */
export function fetchCatalog(): Promise<CatalogFamily[]> {
  catalog ??= fetchChecked('https://fonts.bunny.net/list')
    .then((response) => response.json())
    .then(readCatalog)
    .catch((error: unknown) => {
      catalog = null;
      throw error;
    });
  return catalog;
}

/** Downloads a family's faces, reporting the share done from 0 to 1. */
export async function downloadFamily(
  family: CatalogFamily,
  progress: (done: number) => void,
  signal?: AbortSignal,
): Promise<StoredFamily> {
  const css = await (await fetchChecked(catalogCssUrl(family), signal)).text();
  const faces = readCatalogCss(css);
  if (!faces.length)
    throw new Error('fonts.bunny.net has no latin faces for it');
  let done = 0;
  let total = 0;
  progress(0);
  const fetched = await Promise.all(
    faces.map(async ({ url, ...face }) => {
      const bytes = await fetchBytes(url, signal);
      total += bytes.byteLength;
      if (total > MOST_FAMILY_BYTES)
        throw new Error('this family is too large');
      progress(++done / faces.length);
      return { ...face, bytes };
    }),
  );
  // A plain copy: a caller's family may be a Svelte proxy, which IndexedDB can't clone.
  return {
    id: family.id,
    family: family.family,
    category: family.category,
    weights: [...family.weights],
    italic: family.italic,
    source: 'bunny',
    added: Date.now(),
    faces: fetched,
  };
}

/** Downloads, stores and registers a family, replacing its preview face and any earlier copy. */
export async function addFamily(
  family: CatalogFamily,
  progress: (done: number) => void,
  signal?: AbortSignal,
): Promise<StoredFamily> {
  const entry = await downloadFamily(family, progress, signal);
  await storeFamily(entry);
  unregister(entry.family);
  full.add(entry.family);
  await register(entry.family, entry.faces);
  return entry;
}

/** Deletes a family's bytes and takes its faces, preview included, out of the page. */
export async function removeFamily(family: string): Promise<void> {
  unregister(family);
  full.delete(family);
  previews.delete(family);
  await forgetFamily(family);
}

/** Registers a family's regular latin face from Bunny for a sample, once a page; added families need none. */
export function previewFamily(family: CatalogFamily): Promise<void> {
  if (full.has(family.family)) return Promise.resolve();
  let pending = previews.get(family.family);
  if (!pending) {
    pending = (async () => {
      const css = await (
        await fetchChecked(catalogCssUrl(family, true))
      ).text();
      const face = readCatalogCss(css).find(
        (candidate) => candidate.subset === 'latin',
      );
      if (!face) throw new Error('no latin face');
      const { url, ...rest } = face;
      await register(family.family, [
        { ...rest, bytes: await fetchBytes(url) },
      ]);
    })().catch((error: unknown) => {
      previews.delete(family.family);
      throw error;
    });
    previews.set(family.family, pending);
  }
  return pending;
}

/**
 * Registers the stored families in use, then downloads any in use that this
 * origin has not stored, by the catalogue id the preferences recorded. Never
 * throws: a family that can't be had leaves its field on the fallback stack.
 */
export async function restoreFonts(
  inUse: { family: string; id: string }[],
): Promise<void> {
  try {
    const stored = await storedFamilies();
    const names = new Set(inUse.map((entry) => entry.family));
    await registerStored(stored, names);
    const have = new Set(stored.map((entry) => entry.family));
    const missing = inUse.filter((entry) => !have.has(entry.family));
    if (!missing.length) return;
    const families = await fetchCatalog();
    await Promise.all(
      missing.map(async ({ family, id }) => {
        const found = families.find(
          (entry) => entry.id === id && entry.family === family,
        );
        if (found) await addFamily(found, () => {}).catch(() => {});
      }),
    );
  } catch {}
}
