<script lang="ts">
  import { getContextWindow, type Session } from '../api';
  import { cachedNow, contextTokens, NEAR, nextFade, share, shortCount, stale } from '../context';
  import type { Transcript } from '../transcript.svelte';

  // How full the context is, quiet beside the model chip: a ring and the
  // share. The cached count in the tooltip fades as the provider's cache does,
  // redrawn at each step it reaches rather than on a timer.
  let { session, transcript }: { session: Session; transcript: Transcript } = $props();

  const usage = $derived(transcript.usage);
  let window = $state<{ model: string; tokens: number | null } | null>(null);
  let now = $state(Date.now());

  // The window is read once per model the usage names.
  $effect(() => {
    const model = usage?.model;
    if (!model || window?.model === model) return;
    const controller = new AbortController();
    getContextWindow(session.id, controller.signal)
      .then((read) => (window = { model, tokens: read.effective_context_tokens }))
      .catch(() => {});
    return () => controller.abort();
  });

  $effect(() => {
    if (!usage) return;
    const at = nextFade(usage, now);
    if (at === null) return;
    const timer = setTimeout(() => (now = Date.now()), Math.min(at - Date.now() + 50, 2 ** 31 - 1));
    return () => clearTimeout(timer);
  });

  const unknown = $derived(usage !== null && stale(usage, session.model));
  const tokens = $derived(usage && !unknown ? contextTokens(usage) : null);
  const size = $derived(usage && window?.model === usage.model ? window.tokens : (usage?.context_window_tokens ?? null));
  const percent = $derived(tokens !== null && size ? share(tokens, size) : null);
  const cached = $derived(usage && !unknown ? cachedNow(usage, now) : null);
  const line = $derived(
    percent === null
      ? tokens === null ? 'context unknown' : `${shortCount(tokens)} tokens in context`
      : `${shortCount(tokens!)} of ${shortCount(size!)} tokens${cached === null ? '' : ` · ${shortCount(cached)} cached`}`,
  );
  const RING = 2 * Math.PI * 6;
</script>

{#if usage}
  <button type="button" class="meter" class:near={percent !== null && percent >= NEAR} aria-label={line}>
    <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true">
      <circle cx="8" cy="8" r="6" class="track" />
      {#if percent !== null}<circle cx="8" cy="8" r="6" class="fill" stroke-dasharray="{(RING * Math.min(percent, 100)) / 100} {RING}" transform="rotate(-90 8 8)" />{/if}
    </svg>
    <span class="share">{percent === null ? '—' : `${percent}%`}</span>
    <span class="tip" role="tooltip">{line}</span>
  </button>
{/if}

<style>
  .meter {
    position: relative;
    display: flex;
    flex: none;
    align-items: center;
    gap: 5px;
    padding: 3px 6px;
    color: var(--muted);
    font-size: calc(11.5px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    font-family: inherit;
    background: none;
    border: 0;
    border-radius: 8px;
    cursor: default;
    outline: 0;
  }
  .meter:hover,
  .meter:focus-visible {
    background: var(--hover);
  }
  .meter.near {
    color: var(--danger);
  }
  circle {
    fill: none;
    stroke-width: 2;
  }
  .track {
    stroke: currentColor;
    opacity: 0.22;
  }
  .fill {
    stroke: currentColor;
    stroke-linecap: round;
    transition: stroke-dasharray 300ms ease;
  }
  .tip {
    position: absolute;
    bottom: calc(100% + 6px);
    left: 0;
    z-index: 5;
    padding: 4px 8px;
    color: var(--text);
    font-size: calc(11.5px * var(--ui-scale));
    white-space: nowrap;
    pointer-events: none;
    visibility: hidden;
    background: var(--surface);
    border-radius: 8px;
    box-shadow: 0 2px 10px rgb(0 0 0 / 0.18);
  }
  .meter:hover .tip,
  .meter:focus-visible .tip {
    visibility: visible;
  }
</style>
