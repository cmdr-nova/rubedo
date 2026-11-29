import type { Attachment } from 'svelte/attachments';
import { apiFetch, onApiReconnect } from '../transport';
import { hosted } from '../mode';

export function hostedMedia(path: string): boolean {
  return hosted && path.startsWith('/api/');
}

// Browser media requests would otherwise go to the static site. Keep local
// media URLs untouched and resolve hosted ones through the paired transport.
export function mediaUrl(path: string): string | undefined {
  return hostedMedia(path) ? undefined : path;
}

export function daemonMedia(
  path: string,
): Attachment<HTMLImageElement | HTMLMediaElement> {
  return (element) => {
    if (!hostedMedia(path)) return;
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
        url = URL.createObjectURL(blob);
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
      if (url) URL.revokeObjectURL(url);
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
