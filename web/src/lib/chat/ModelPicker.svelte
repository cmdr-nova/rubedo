<script lang="ts">
  import { configureSession, getContextWindow, type Session } from '../api';
  import { cachedNow, contextTokens, NEAR, nextFade, share, shortCount, stale, type Usage } from '../context';
  import ModelChoice from '../ModelChoice.svelte';
  import { sessions } from '../sessions.svelte';

  // The session's model, reasoning effort and context fill in one pill; it
  // opens a pane to change the provider, model and effort for this session.
  let {
    session,
    usage = null,
    down = false,
  }: {
    session: Session;
    usage?: Usage | null;
    /** Opens the pane below the chip (window title bar, phone top bar) rather than above it. */
    down?: boolean;
  } = $props();
  let open = $state(false);
  let profile = $state<string | null>(null);
  let model = $state<string | null>(null);
  let effort = $state<string | null>(null);
  let saving = $state(false);
  let problem = $state('');
  let picker = $state<HTMLElement>();
  let pane = $state<HTMLElement>();
  let shift = $state(0);

  const changed = $derived(profile !== session.provider_profile || model !== session.model || effort !== session.effort);

  // Context fill and cache fade, as in the terminal footer.
  let window = $state<{ model: string; tokens: number | null } | null>(null);
  let now = $state(Date.now());

  $effect(() => {
    const usedModel = usage?.model;
    if (!usedModel || window?.model === usedModel) return;
    const controller = new AbortController();
    getContextWindow(session.id, controller.signal)
      .then((read) => (window = { model: usedModel, tokens: read.effective_context_tokens }))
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
  const size = $derived(usage && window && window.model === usage.model ? window.tokens : (usage?.context_window_tokens ?? null));
  const percent = $derived(tokens !== null && size ? share(tokens, size) : null);
  const cached = $derived(usage && !unknown ? cachedNow(usage, now) : null);
  const contextLine = $derived(
    !usage
      ? null
      : percent === null
        ? tokens === null ? 'context unknown' : `${shortCount(tokens)} tokens in context`
        : `${shortCount(tokens!)} of ${shortCount(size!)} tokens${cached === null ? '' : ` · ${shortCount(cached)} cached`}`,
  );
  const RING = 2 * Math.PI * 5.2;

  const tier = $derived.by(() => {
    switch (session.effort) {
      case 'minimal':
      case 'extra-low':
      case 'low':
        return { n: 1, tone: 'low' };
      case 'medium':
        return { n: 2, tone: 'medium' };
      case 'high':
        return { n: 3, tone: 'high' };
      case 'xhigh':
      case 'max':
        return { n: 4, tone: 'xhigh' };
      default:
        return null;
    }
  });

  const label = $derived(
    [session.model ?? 'model', session.effort ? `effort: ${session.effort}` : null, contextLine].filter(Boolean).join(' · '),
  );

  function show() {
    [profile, model, effort, problem] = [session.provider_profile, session.model, session.effort, ''];
    open = !open;
  }

  $effect(() => {
    if (!open) return;
    shift = 0;
    queueMicrotask(() => {
      if (!pane || !picker) return;
      const box = (picker.closest('.window') ?? document.documentElement).getBoundingClientRect();
      const rect = pane.getBoundingClientRect();
      if (rect.right > box.right - 8) shift = Math.round(box.right - 8 - rect.right);
      else if (rect.left < box.left + 8) shift = Math.round(box.left + 8 - rect.left);
    });
    const away = (event: PointerEvent) => !pane?.contains(event.target as Node) && !(event.target as Element).closest('.model-chip') && (open = false);
    const key = (event: KeyboardEvent) => event.key === 'Escape' && (open = false);
    document.addEventListener('pointerdown', away, true);
    document.addEventListener('keydown', key);
    return () => {
      document.removeEventListener('pointerdown', away, true);
      document.removeEventListener('keydown', key);
    };
  });

  async function apply() {
    saving = true;
    problem = '';
    try {
      await configureSession(session.id, { provider_profile: profile, model, effort });
      await sessions.refresh();
      open = false;
    } catch (error) {
      problem = String((error as Error).message ?? error);
    } finally {
      saving = false;
    }
  }
</script>

<span class="picker nodrag" bind:this={picker}>
  <button
    type="button"
    class="model-chip"
    class:has-effort={tier !== null}
    aria-expanded={open}
    aria-label={label}
    title={label}
    onclick={show}
  >
    <span class="name">{session.model ?? 'model'}</span>
    {#if usage}
      <span class="sep" aria-hidden="true">·</span>
      <span class="ctx" class:near={percent !== null && percent >= NEAR}>
        <svg viewBox="0 0 14 14" width="13" height="13" aria-hidden="true">
          <circle cx="7" cy="7" r="5.2" class="track" />
          {#if percent !== null}<circle cx="7" cy="7" r="5.2" class="fill" stroke-dasharray="{(RING * Math.min(percent, 100)) / 100} {RING}" transform="rotate(-90 7 7)" />{/if}
        </svg>
        <span class="share">{percent === null ? '—' : `${percent}%`}</span>
      </span>
    {/if}
    {#if tier}
      <span class="effort-capsules" aria-hidden="true">
        {#each [1, 2, 3, 4] as step (step)}
          <span class={step <= tier.n ? `lit ${tier.tone}` : ''}></span>
        {/each}
      </span>
    {/if}
  </button>
  {#if open}
    <div class="pane nowheel holds-wheel" class:down bind:this={pane} style:transform={shift ? `translateX(${shift}px)` : undefined} role="dialog" aria-label="model for this session">
      <ModelChoice bind:profile bind:model bind:effort />
      {#if problem}<p class="problem">{problem}</p>{/if}
      <div class="actions">
        <span class="note">from the next turn on</span>
        <button type="button" class="apply" disabled={!changed || saving} onclick={apply}>{saving ? 'switching…' : 'switch'}</button>
      </div>
    </div>
  {/if}
</span>

<style>
  .picker {
    position: relative;
    display: inline-flex;
    min-width: 0;
  }
  .model-chip {
    position: relative;
    display: inline-flex;
    align-items: center;
    gap: 5px;
    height: 26px;
    max-width: 100%;
    padding: 0 9px;
    overflow: hidden;
    color: var(--muted);
    font: inherit;
    font-size: calc(11.5px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    line-height: 1;
    white-space: nowrap;
    background: var(--well);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
    transition: background-color 120ms ease, color 120ms ease;
  }
  .model-chip.has-effort {
    height: 28px;
    padding-bottom: 4px;
  }
  .model-chip:hover,
  .model-chip[aria-expanded='true'] {
    color: var(--text);
    background: var(--field);
  }
  .name {
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .sep {
    flex: none;
    color: var(--faint);
  }
  .ctx {
    display: inline-flex;
    flex: none;
    align-items: center;
    gap: 4px;
  }
  .ctx.near {
    color: var(--danger);
  }
  circle {
    fill: none;
    stroke-width: 2.1;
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
  /* Four individually rounded capsules along the bottom edge of the chip. */
  .effort-capsules {
    position: absolute;
    right: 8px;
    bottom: 2.5px;
    left: 8px;
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    gap: 4px;
    height: 3px;
    pointer-events: none;
  }
  .effort-capsules span {
    background: color-mix(in oklab, var(--text) 15%, transparent);
    border-radius: 999px;
  }
  .effort-capsules span.lit.low {
    background: var(--you);
  }
  .effort-capsules span.lit.medium {
    background: var(--accent);
  }
  .effort-capsules span.lit.high {
    background: oklch(from var(--accent) l calc(c * 1.25) calc(h + 28));
  }
  .effort-capsules span.lit.xhigh {
    background: var(--danger);
  }
  .pane {
    position: absolute;
    bottom: calc(100% + 8px);
    left: 0;
    z-index: 20;
    width: min(340px, calc(100vw - 24px));
    padding: 14px;
    background: var(--surface);
    border-radius: 14px;
    box-shadow: var(--shadow-lg);
  }
  .pane.down {
    top: calc(100% + 6px);
    bottom: auto;
    left: 0;
  }
  .actions {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-top: 12px;
  }
  .note {
    color: var(--faint);
    font-size: calc(11.5px * var(--ui-scale));
  }
  .apply {
    height: 30px;
    padding: 0 14px;
    color: var(--surface);
    font: inherit;
    font-size: calc(12.5px * var(--ui-scale));
    font-weight: 560;
    background: var(--accent);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
  }
  .apply:disabled {
    opacity: 0.4;
    cursor: default;
  }
  .problem {
    margin: 8px 0 0;
    color: var(--danger);
    font-size: calc(12.5px * var(--ui-scale));
  }
</style>
