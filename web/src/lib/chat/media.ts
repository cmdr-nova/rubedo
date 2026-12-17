import type { Attachment } from 'svelte/attachments';
import { apiFetch, onApiReconnect } from '../api/transport';
import { paired } from '../pairing/mode';

export function pairedMedia(path: string): boolean {
  return paired && path.startsWith('/api/');
}

// Browser media requests would otherwise go to the static site. Keep local
// media URLs untouched and resolve paired ones through the paired transport.
export function mediaUrl(path: string): string | undefined {
  return pairedMedia(path) ? undefined : path;
}

const MEDIA_CACHE_LIMIT = 64;
/**
 * Object URLs of paired images, least recently used first, so an image that
 * scrolls back into view shows without another read. Audio and video keep
 * their own URL until they unmount, since revoking it would stop a player
 * that still reads from it.
 */
const images = new Map<string, string>();

function cachedImage(path: string): string | undefined {
  const url = images.get(path);
  if (url) {
    images.delete(path);
    images.set(path, url);
  }
  return url;
}

/** The cached URL for `path`, made from `blob` when no other load made one first. */
function cacheImage(path: string, blob: Blob): string {
  const known = cachedImage(path);
  if (known) return known;
  const url = URL.createObjectURL(blob);
  images.set(path, url);
  for (const [oldest, evicted] of images) {
    if (images.size <= MEDIA_CACHE_LIMIT) break;
    images.delete(oldest);
    URL.revokeObjectURL(evicted);
  }
  return url;
}

export function daemonMedia(
  path: string,
): Attachment<HTMLImageElement | HTMLMediaElement> {
  return (element) => {
    if (!pairedMedia(path)) return;
    const image = element instanceof HTMLImageElement;
    const cached = image ? cachedImage(path) : undefined;
    if (cached) {
      element.src = cached;
      return;
    }
    let active: AbortController | undefined;
    let url: string | undefined;
    let visible = false;

    async function load() {
      if (!visible || url) return;
      active?.abort();
      const controller = (active = new AbortController());
      try {
        const blob = await mediaBlob(path, controller.signal);
        if (controller.signal.aborted) return;
        url = image ? cacheImage(path, blob) : URL.createObjectURL(blob);
        element.src = url;
        observer.disconnect();
        stopReconnect();
      } catch {
        if (!controller.signal.aborted)
          element.dispatchEvent(new Event('error'));
      } finally {
        if (active === controller) active = undefined;
      }
    }

    const observer = new IntersectionObserver(
      ([entry]) => {
        visible = entry?.isIntersecting === true;
        if (!active) void load();
      },
      { rootMargin: '200px' },
    );
    const stopReconnect = onApiReconnect(load);
    observer.observe(element);
    return () => {
      observer.disconnect();
      stopReconnect();
      active?.abort();
      if (url && !image) URL.revokeObjectURL(url);
    };
  };
}

export async function mediaBlob(path: string, signal?: AbortSignal) {
  const response = await (path.startsWith('/api/')
    ? apiFetch(path, { signal })
    : fetch(path, { signal }));
  if (!response.ok) {
    await response.body?.cancel().catch(() => {});
    throw new Error('Media unavailable');
  }
  return response.blob();
}
