// What the context meter says, as the terminal footer's does: how full the
// context is, and how much of the prompt a request would read from cache.

import type { components } from './api.gen';

export type Usage = components['schemas']['Usage'];

/** Where compaction starts; the share turns to a warning from here. */
export const NEAR = 90;

/** What the context holds after a reply: the total, or the prompt and completion when no total was reported. */
export function contextTokens(usage: Usage): number | null {
  if (usage.total_tokens !== null && usage.total_tokens >= 0) return usage.total_tokens;
  if (usage.prompt_tokens === null || usage.prompt_tokens < 0) return null;
  return usage.prompt_tokens + Math.max(0, usage.completion_tokens ?? 0);
}

/** What a request would read from cache at `now`: the measured count until the cache starts to fade, then each step it has reached. */
export function cachedNow(usage: Usage, now: number): number | null {
  let cached = usage.cached_prompt_tokens;
  for (const step of usage.cache_fade) {
    if (Date.parse(step.at) > now) break;
    cached = step.cached_tokens;
  }
  return cached !== null && cached >= 0 ? cached : null;
}

/** When the cache next fades, so a view re-renders then and not on a timer; null when it has settled. */
export function nextFade(usage: Usage, now: number): number | null {
  for (const step of usage.cache_fade) {
    const at = Date.parse(step.at);
    if (at > now) return at;
  }
  return null;
}

/** The percent of the window the context fills. */
export function share(tokens: number, window: number): number {
  return Math.round((100 * tokens) / window);
}

/** Usage a different model reported says nothing about the model in use now. */
export function stale(usage: Usage, model: string | null): boolean {
  return usage.model !== null && model !== null && usage.model !== model;
}

/** Token counts to about three digits: 812, 4.2k, 392k, 1.2m. */
export function shortCount(n: number): string {
  if (n < 1_000) return String(n);
  if (n < 10_000) return `${(n / 1_000).toFixed(1).replace(/\.0$/, '')}k`;
  if (n < 999_500) return `${Math.round(n / 1_000)}k`;
  return `${(n / 1_000_000).toFixed(1).replace(/\.0$/, '')}m`;
}
