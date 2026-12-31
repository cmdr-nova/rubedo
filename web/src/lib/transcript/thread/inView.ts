import type { Attachment } from 'svelte/attachments';
import type { HistoryEntry } from '../../api';

/**
 * Reads what some calls did once their row nears the view. It lives in each
 * call's trace, which a page may only reference.
 */
export const readTraces =
  (
    calls: HistoryEntry[],
    read: (calls: HistoryEntry[]) => Promise<void>,
  ): Attachment =>
  (element) => {
    const observer = new IntersectionObserver(
      ([entry]) => {
        // Opening a call can retry a failed read.
        if (entry.isIntersecting) read(calls).catch(() => {});
      },
      { rootMargin: '200px' },
    );
    observer.observe(element);
    return () => observer.disconnect();
  };
