<script lang="ts">
  import { untrack } from 'svelte';
  import { getContextSummary, getContextWindow, models, type Session } from '../api';
  import {
    cachedNow,
    cacheExpiryAt,
    computeSegments,
    contextTokens,
    effortTone,
    formatCountdown,
    isCacheWarm,
    NEAR,
    nextFade,
    share,
    shortCount,
    stale,
    type ContextSummary,
    type HistoryEntry,
    type SegmentKey,
    type Usage,
  } from '../context';
  import EffortBar from '../EffortBar.svelte';
  import { busy } from '../live.svelte';
  import ModelChoice from '../ModelChoice.svelte';
  import { acquireModelChoice, type ModelChoiceBinding } from './model-choice-state.svelte';

  // The session's model, reasoning effort and context fill in one pill; it
  // opens a filterable palette of all providers and models to switch the
  // session's model or effort. When picked while the session is busy, the
  // choice is queued for the next turn and applied as soon as the turn finishes.
  let {
    session,
    usage = null,
    entries = [],
    down = false,
    inline = false,
  }: {
    session: Session;
    usage?: Usage | null;
    entries?: HistoryEntry[];
    /** Opens the pane below the chip (window title bar, phone top bar) rather than above it. */
    down?: boolean;
    /** In the undocked context window's body: renders the interactive context meter and model pill directly. */
    inline?: boolean;
  } = $props();
  let open = $state(false);
  let profile = $state<string | null>(null);
  let model = $state<string | null>(null);
  let effort = $state<string | null>(null);
  // Docked and undocked pickers share one session-bound save lane.
  let binding = $state.raw<ModelChoiceBinding | null>(null);
  let popupScope: object = {};
  let picker = $state<HTMLElement>();
  let pane = $state<HTMLElement>();
  let tipEl = $state<HTMLElement>();
  let shift = $state(0);
  let hoveredPill = $state(false);
  let hoveredSeg = $state<SegmentKey | null>(null);

  const pickerSessionId = $derived(session.id);
  const queue = $derived(binding?.sessionId === pickerSessionId ? binding.lane.queue : null);
  const queued = $derived(queue?.pending?.choice ?? null);
  const problem = $derived(queue?.problem ?? '');
  const shownProfile = $derived(queued ? queued.provider_profile : session.provider_profile);
  const shownModel = $derived(queued ? queued.model : session.model);
  const shownEffort = $derived(queued ? queued.effort : session.effort);

  $effect(() => {
    const sessionId = pickerSessionId;
    const next = untrack(() => acquireModelChoice(sessionId, busy(session)));
    binding = next;
    untrack(() => {
      [profile, model, effort] = [session.provider_profile, session.model, session.effort];
      popupScope = {};
      open = false;
    });
    return () => next.release();
  });

  $effect(() => {
    const current = binding;
    const working = busy(session);
    if (current?.sessionId === session.id) untrack(() => current.observe(working));
  });

  // Read the active profile's model catalog so the effort strip has the exact
  // number of effort capsules that this model actually supports.
  let modelEfforts = $state<{ profile: string; byModel: Map<string, string[]> } | null>(null);

  $effect(() => {
    const prof = shownProfile;
    if (!prof || modelEfforts?.profile === prof) return;
    const controller = new AbortController();
    models(prof)
      .then((list) => {
        if (controller.signal.aborted) return;
        modelEfforts = {
          profile: prof,
          byModel: new Map(list.map((m) => [m.id, m.efforts.map((e) => e.id)])),
        };
      })
      .catch(() => {});
    return () => controller.abort();
  });

  // Context fill, prepared sections summary, and cache fade.
  let window = $state<{ model: string; tokens: number | null } | null>(null);
  let summary = $state<ContextSummary | null>(null);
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

  // Fetch the prepared context summary once per (session, model) once a turn has
  // run (`usage?.model`), rather than on every tool step (`observed_at`), because
  // `/sessions/{id}/context?view=summary` renders the history section on the daemon.
  // A pending one (no request prepared yet) is read again only when a turn starts
  // or ends: the answer itself must not rerun this, or it asks again at once, forever.
  let summaryKey: string | null = null;
  $effect(() => {
    const usedModel = usage?.model;
    if (!usedModel) return;
    void busy(session);
    const key = `${session.id}:${usedModel}`;
    if (summaryKey === key && untrack(() => summary?.state) === 'ready') return;
    const controller = new AbortController();
    getContextSummary(session.id, controller.signal)
      .then((read) => {
        if (!controller.signal.aborted) {
          summary = read;
          summaryKey = key;
        }
      })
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

  // While the hover card or undocked context window is shown and the cache is counting down, tick every second.
  $effect(() => {
    if ((!hoveredPill && !inline) || !usage) return;
    const expiry = cacheExpiryAt(usage);
    if (expiry === null || expiry <= now) return;
    const interval = setInterval(() => (now = Date.now()), 1000);
    return () => clearInterval(interval);
  });

  const unknown = $derived(usage !== null && stale(usage, shownModel));
  const tokens = $derived(usage && !unknown ? contextTokens(usage) : null);
  const size = $derived(usage && window && window.model === usage.model ? window.tokens : (usage?.context_window_tokens ?? null));
  const percent = $derived(tokens !== null && size ? share(tokens, size) : null);
  const cached = $derived(usage && !unknown ? cachedNow(usage, now) : null);
  const warm = $derived(usage && !unknown ? isCacheWarm(usage, now) : false);
  const expiryAt = $derived(usage && !unknown ? cacheExpiryAt(usage) : null);

  const ttlBadgeText = $derived.by(() => {
    if (!usage || unknown) return null;
    if (warm) {
      if (expiryAt !== null && expiryAt > now) {
        return `cache warm · ${formatCountdown(expiryAt, now)}`;
      }
      if (cached !== null && cached > 0) {
        return `cache warm · ${shortCount(cached)}`;
      }
      return 'cache warm';
    }
    if (usage.cache_fade.length > 0 || usage.cached_prompt_tokens !== null) {
      return 'cache expired';
    }
    return null;
  });

  const triggerFreePct = $derived(summary?.compaction?.trigger_free_percent ?? (100 - NEAR));
  const compactPct = $derived(Math.max(10, Math.min(95, 100 - triggerFreePct)));
  const compactAtTokens = $derived(size ? Math.round((size * compactPct) / 100) : null);
  const untilCompactTokens = $derived(tokens !== null && compactAtTokens !== null ? Math.max(0, compactAtTokens - tokens) : null);

  const segments = $derived(tokens !== null && tokens > 0 ? computeSegments(tokens, summary, entries) : []);
  const activeSeg = $derived(hoveredSeg ? (segments.find((s) => s.key === hoveredSeg) ?? null) : null);

  const contextLine = $derived(
    !usage
      ? null
      : percent === null
        ? tokens === null ? 'context unknown' : `${shortCount(tokens)} tokens in context`
        : `${shortCount(tokens!)} of ${shortCount(size!)} tokens${cached === null ? '' : ` · ${shortCount(cached)} cached`}`,
  );
  const RING = 2 * Math.PI * 5;

  const ringArcs = $derived.by(() => {
    if (tokens === null || !size || size <= 0 || !segments.length) return [];
    let offset = 0;
    return segments.map((seg) => {
      const len = RING * Math.min(1, seg.tokens / size);
      const arc = { key: seg.key, len, offset, color: warm ? seg.color : 'var(--faint)' };
      offset += len;
      return arc;
    });
  });

  const knownEfforts = $derived(
    (shownModel && modelEfforts?.profile === shownProfile ? modelEfforts.byModel.get(shownModel) : undefined) ?? [],
  );

  const tier = $derived.by(() => {
    const tone = effortTone(shownEffort);
    if (!tone) return null;
    const known = knownEfforts.length ? knownEfforts : undefined;
    // Like TUI's effortSteps: 'none' and 'off' fill 0 capsules; positive tiers fill 1..steps.length.
    const steps = known ? known.filter((id) => id !== 'none' && id !== 'off') : null;
    if (steps && steps.length > 0) {
      const idx = shownEffort ? steps.indexOf(shownEffort) : -1;
      const n = tone === 'none' ? 0 : idx >= 0 ? idx + 1 : Math.min(steps.length, 2);
      return { n, total: steps.length, tone };
    }
    const fallbackN = tone === 'none' ? 0 : tone === 'low' ? 1 : tone === 'medium' ? 2 : 3;
    const fallbackTotal = tone === 'xhigh' ? 4 : 3;
    return { n: tone === 'xhigh' ? 4 : fallbackN, total: fallbackTotal, tone };
  });

  const label = $derived(
    [
      shownModel ?? 'model',
      session.fast ? 'Fast mode on' : null,
      shownEffort ? `effort: ${shownEffort}` : null,
      queued ? (problem ? 'model choice not saved' : 'queued for next turn') : null,
      problem || null,
      contextLine,
    ]
      .filter(Boolean)
      .join(' · '),
  );

  function show() {
    [profile, model, effort] = [shownProfile, shownModel, shownEffort];
    popupScope = {};
    open = !open;
  }

  function clampX(el: HTMLElement | undefined): number {
    if (!el || !picker) return 0;
    const win = picker.closest('.window:not(.auto-height)');
    const box = (win ?? document.documentElement).getBoundingClientRect();
    const rect = el.getBoundingClientRect();
    if (rect.right > box.right - 8) return Math.round(box.right - 8 - rect.right);
    if (rect.left < box.left + 8) return Math.round(box.left + 8 - rect.left);
    return 0;
  }

  $effect(() => {
    if (!hoveredPill || open || inline) return;
    shift = 0;
    queueMicrotask(() => (shift = clampX(tipEl)));
  });

  $effect(() => {
    if (!open) return;
    shift = 0;
    queueMicrotask(() => (shift = clampX(pane)));
    const away = (event: PointerEvent) => !pane?.contains(event.target as Node) && !(event.target as Element).closest('.model-chip') && (open = false);
    const key = (event: KeyboardEvent) => event.key === 'Escape' && (open = false);
    document.addEventListener('pointerdown', away, true);
    document.addEventListener('keydown', key);
    return () => {
      document.removeEventListener('pointerdown', away, true);
      document.removeEventListener('keydown', key);
    };
  });

  function save(nextProfile: string | null, nextModel: string | null, nextEffort: string | null, closeAfter: boolean) {
    const current = binding;
    if (!current || current.sessionId !== session.id) return;
    const scope = popupScope;
    current.observe(busy(session));
    current.choose({ provider_profile: nextProfile, model: nextModel, effort: nextEffort }, closeAfter, () => {
      if (binding === current && popupScope === scope) open = false;
    });
    if (closeAfter && busy(session)) open = false;
  }

  function retry() {
    const current = binding;
    if (!current || current.sessionId !== session.id) return;
    current.observe(busy(session));
    current.retry();
  }
</script>

{#snippet meterContent()}
  {#if percent !== null && size !== null && tokens !== null && segments.length > 0}
    {@const windowShare = Math.min(1, tokens / size)}
    <div class="m2-head">
      <span><strong>{shortCount(tokens)}</strong> / {shortCount(size)} ({percent}%)</span>
      {#if ttlBadgeText}
        <span class="ttl-badge" class:warm>{ttlBadgeText}</span>
      {/if}
    </div>
    <div class="m2-bar-wrap">
      <div
        class="m2-track"
        class:has-hover={activeSeg !== null}
        role="presentation"
        onmouseenter={() => {
          if (!hoveredSeg && segments.length > 0) hoveredSeg = segments[0].key;
        }}
        onmouseleave={() => (hoveredSeg = null)}
      >
        {#each segments as seg (seg.key)}
          {@const widthPct = activeSeg ? seg.perceptualPct : seg.perceptualPct * windowShare}
          <div
            class="seg"
            class:active={activeSeg?.key === seg.key}
            style:width="{widthPct}%"
            style:background={seg.color}
            role="presentation"
            onmouseenter={() => (hoveredSeg = seg.key)}
          ></div>
        {/each}
        <div class="compact-zone" style:width="{100 - compactPct}%"></div>
      </div>
      <span class="m2-status" style:color={activeSeg ? activeSeg.color : 'var(--muted)'} style:font-weight={activeSeg ? '600' : '400'}>
        {#if activeSeg}
          {activeSeg.label} · {shortCount(activeSeg.tokens)} ({Math.round((activeSeg.tokens / tokens) * 100) || '<1'}%)
        {:else if untilCompactTokens !== null}
          {shortCount(untilCompactTokens)} until compaction
        {/if}
      </span>
      {#if compactAtTokens !== null}
        <span class="compact-lbl" class:hidden={activeSeg !== null} style:left="{compactPct}%">
          {shortCount(compactAtTokens)}
        </span>
      {/if}
    </div>
  {:else if contextLine}
    <span class="context-line">{contextLine}</span>
  {:else}
    <span class="context-line muted">no context usage yet</span>
  {/if}
{/snippet}

{#snippet fastIndicator()}
  {#if session.fast}
    <span class="fast-indicator" title="Fast mode on" aria-hidden="true">
      <svg viewBox="0 0 24 24" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
        <path d="m13 2-9 12h7l-1 8 10-12h-7z" />
      </svg>
    </span>
  {/if}
{/snippet}

{#snippet choicePane()}
  {#if open}
    <div
      class="pane nowheel holds-wheel"
      class:down
      bind:this={pane}
      style:transform={shift ? `translateX(${shift}px)` : undefined}
      role="dialog"
      aria-label="model for this session"
    >
      <ModelChoice
        bind:profile
        bind:model
        bind:effort
        currentProfile={shownProfile}
        currentModel={shownModel}
        autofocus
        onpick={(p, m, e) => save(p, m, e, true)}
        oneffort={(e) => save(profile, model, e, false)}
      />
      {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
      {#if queued && !queue?.inflight}
        <p class="pending">{problem ? 'Model choice not saved.' : 'Model choice queued for the next idle turn.'} <button type="button" onclick={retry}>Retry</button></p>
      {/if}
    </div>
  {/if}
{/snippet}

{#if inline}
  <div class="picker inline-meter nodrag" class:open bind:this={picker} role="group" onmouseleave={() => (hoveredSeg = null)}>
    {@render meterContent()}
    <div class="inline-controls">
      <div class="model-pick-wrap">
        <button type="button" class="model-pick-row model-chip" aria-expanded={open} aria-label={label} onclick={show}>
          <span class="mp-left">
            <span class="mp-name">{shownModel ?? 'model'}</span>
            {@render fastIndicator()}
            {#if shownProfile}
              <span class="mp-prof">{shownProfile}</span>
            {/if}
          </span>
          <span class="mp-chev" aria-hidden="true">▾</span>
        </button>
        {@render choicePane()}
      </div>
      {#if knownEfforts.length > 0}
        <EffortBar efforts={knownEfforts} value={shownEffort} onpick={(opt) => save(shownProfile, shownModel, opt, false)} />
      {/if}
      {#if problem && !open}<p class="problem">{problem}</p>{/if}
    </div>
  </div>
{:else}
  <span
    class="picker nodrag"
    class:open
    class:hovered={hoveredPill && !open}
    bind:this={picker}
    role="group"
    onmouseenter={() => {
      now = Date.now();
      hoveredPill = true;
    }}
    onmouseleave={() => {
      hoveredPill = false;
      hoveredSeg = null;
    }}
  >
    <button
      type="button"
      class="model-chip"
      class:has-effort={tier !== null}
      aria-expanded={open}
      aria-label={label}
      onclick={show}
    >
      <span class="name">{shownModel ?? 'model'}</span>
      {@render fastIndicator()}
      {#if problem}<span class="error-mark" aria-hidden="true">!</span>{/if}
      {#if usage}
        <span class="sep" aria-hidden="true">·</span>
        <span class="ctx" class:near={percent !== null && percent >= compactPct} class:cold={!warm}>
          <svg viewBox="0 0 14 14" width="13" height="13" aria-hidden="true">
            <circle cx="7" cy="7" r="5" class="track" />
            {#if ringArcs.length > 0}
              {#each ringArcs as arc (arc.key)}
                <circle
                  cx="7"
                  cy="7"
                  r="5"
                  class="seg-arc"
                  stroke={arc.color}
                  stroke-dasharray="{arc.len} {RING}"
                  stroke-dashoffset={-arc.offset}
                  transform="rotate(-90 7 7)"
                />
              {/each}
            {:else if percent !== null}
              <circle cx="7" cy="7" r="5" class="fill" stroke-dasharray="{(RING * Math.min(percent, 100)) / 100} {RING}" transform="rotate(-90 7 7)" />
            {/if}
          </svg>
          <span class="share">{percent === null ? '—' : `${percent}%`}</span>
        </span>
      {/if}
      {#if tier && tier.total > 0}
        <span class="effort-capsules" style:--steps={tier.total} aria-hidden="true">
          {#each Array.from({ length: tier.total }, (_, i) => i + 1) as step (step)}
            <span class={step <= tier.n ? `lit step-${Math.min(4, Math.ceil((step / tier.total) * 4))}` : ''}></span>
          {/each}
        </span>
      {/if}
    </button>
    {#if !open && (problem || contextLine || session.fast)}
      <div
        class="tip"
        class:down
        class:rich={percent !== null && size !== null && segments.length > 0}
        bind:this={tipEl}
        style:transform={shift ? `translateX(${shift}px)` : undefined}
        role="tooltip"
      >
        {#if session.fast}<div>Fast mode on</div>{/if}
        {#if problem}<div class="tip-problem">{problem}</div>{/if}
        {#if contextLine}{@render meterContent()}{/if}
      </div>
    {/if}
    {@render choicePane()}
  </span>
{/if}

<style>
  .picker {
    --c-sys: oklch(from var(--accent) 0.72 0.11 calc(h - 60));
    --c-msg: var(--you);
    --c-tool: var(--accent);
    --c-img: oklch(from var(--accent) 0.78 0.16 calc(h + 38));
    position: relative;
    display: inline-flex;
    min-width: 0;
  }
  .picker.hovered {
    z-index: 15;
  }
  .picker.open {
    z-index: 30;
  }
  :global(:root[data-albedo-theme='light']) .picker {
    --c-sys: oklch(from var(--accent) 0.48 0.12 calc(h - 60));
    --c-msg: var(--you);
    --c-tool: var(--accent);
    --c-img: oklch(from var(--accent) 0.52 0.18 calc(h + 38));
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
  .fast-indicator {
    display: inline-flex;
    flex: none;
    align-self: center;
    color: var(--accent);
  }
  .model-chip.has-effort {
    height: 28px;
    padding-bottom: 4px;
  }
  .inline-controls {
    display: flex;
    flex-direction: column;
    gap: 5px;
    padding: 6px;
    background: var(--well);
    border-radius: 10px;
  }
  .model-pick-wrap {
    position: relative;
  }
  .model-chip.model-pick-row {
    width: 100%;
    height: auto;
    justify-content: space-between;
    padding: 6px 8px;
    line-height: 1.25;
    background: none;
    border-radius: 7px;
  }
  .model-chip.model-pick-row:hover,
  .model-chip.model-pick-row[aria-expanded='true'] {
    background: var(--hover);
  }
  .mp-left {
    display: flex;
    align-items: baseline;
    gap: 6px;
    min-width: 0;
  }
  .mp-name {
    font-size: calc(12px * var(--ui-scale));
    font-weight: 600;
    color: var(--text);
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .mp-prof {
    flex: none;
    font-family: var(--mono);
    font-size: calc(10.5px * var(--ui-scale));
    color: var(--muted);
  }
  .mp-chev {
    flex: none;
    color: var(--muted);
    font-size: calc(11px * var(--ui-scale));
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
  .error-mark {
    color: var(--danger);
    font-weight: 700;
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
  .ctx.cold {
    color: var(--faint);
  }
  .ctx.cold svg {
    opacity: 0.45;
  }
  .ctx.near {
    color: var(--danger);
  }
  circle {
    fill: none;
    stroke-width: 2.2;
  }
  .track {
    stroke: currentColor;
    opacity: 0.2;
  }
  .seg-arc {
    transition: stroke-dasharray 240ms ease, stroke-dashoffset 240ms ease, stroke 200ms ease;
  }
  .fill {
    stroke: currentColor;
    stroke-linecap: round;
    transition: stroke-dasharray 300ms ease;
  }
  /* Individually rounded capsules along the bottom edge of the chip, one per effort step the model supports. */
  .effort-capsules {
    position: absolute;
    right: 8px;
    bottom: 2px;
    left: 8px;
    display: grid;
    grid-template-columns: repeat(var(--steps, 3), 1fr);
    align-items: end;
    gap: 4px;
    height: 4px;
    pointer-events: none;
  }
  .effort-capsules span {
    height: 3px;
    background: color-mix(in oklab, var(--text) 12%, transparent);
    border-radius: 999px;
  }
  .effort-capsules span.lit.step-1 {
    height: 2px;
    background: oklch(from var(--accent) 0.44 calc(c * 0.6) calc(h - 14));
  }
  .effort-capsules span.lit.step-2 {
    height: 2.6px;
    background: oklch(from var(--accent) 0.61 calc(c * 1.05) h);
  }
  .effort-capsules span.lit.step-3 {
    height: 3.3px;
    background: oklch(from var(--accent) 0.78 calc(c * 1.45) calc(h + 14));
  }
  .effort-capsules span.lit.step-4 {
    height: 4px;
    background: oklch(from var(--accent) 0.93 calc(c * 1.7) calc(h + 26));
    box-shadow: 0 0 6px oklch(from var(--accent) 0.86 calc(c * 1.6) calc(h + 22));
  }
  :global(:root[data-albedo-theme='light']) .effort-capsules span.lit.step-1 {
    background: oklch(from var(--accent) 0.76 calc(c * 0.55) calc(h - 10));
  }
  :global(:root[data-albedo-theme='light']) .effort-capsules span.lit.step-2 {
    background: oklch(from var(--accent) 0.64 calc(c * 0.95) h);
  }
  :global(:root[data-albedo-theme='light']) .effort-capsules span.lit.step-3 {
    background: oklch(from var(--accent) 0.52 calc(c * 1.3) calc(h + 12));
  }
  :global(:root[data-albedo-theme='light']) .effort-capsules span.lit.step-4 {
    background: oklch(from var(--accent) 0.42 calc(c * 1.6) calc(h + 22));
    box-shadow: none;
  }
  .tip {
    position: absolute;
    bottom: calc(100% + 5px);
    left: 0;
    z-index: 15;
    padding: 5px 9px;
    color: var(--text);
    font-size: calc(11.5px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
    pointer-events: auto;
    visibility: hidden;
    opacity: 0;
    background: var(--surface);
    border-radius: 8px;
    box-shadow: 0 8px 24px rgb(0 0 0 / 0.26), inset 0 0 0 1px color-mix(in oklab, var(--text) 10%, transparent);
    transition: opacity 120ms ease, visibility 120ms ease;
  }
  .tip-problem {
    max-width: 280px;
    color: var(--danger);
    white-space: normal;
  }
  /* Invisible hover bridge so moving the cursor from .model-chip into .tip never drops :hover. */
  .tip::before {
    content: '';
    position: absolute;
    right: 0;
    bottom: 100%;
    left: 0;
    height: 8px;
  }
  .tip.down {
    top: calc(100% + 5px);
    bottom: auto;
  }
  .tip.down::before {
    top: -8px;
    bottom: auto;
  }
  .tip.rich {
    width: 280px;
    padding: 10px 12px;
    border-radius: 11px;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .picker:hover .tip,
  .model-chip:focus-visible + .tip {
    visibility: visible;
    opacity: 1;
  }
  .picker.inline-meter {
    display: flex;
    flex-direction: column;
    gap: 8px;
    width: 100%;
    padding: 12px 14px;
    color: var(--text);
    font-size: calc(11.5px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .context-line.muted {
    color: var(--muted);
  }
  .m2-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    font-size: calc(11px * var(--ui-scale));
    min-height: 18px;
  }
  .m2-head strong {
    font-family: var(--mono);
    font-weight: 650;
  }
  .ttl-badge {
    display: inline-flex;
    align-items: center;
    padding: 1.5px 6px;
    border-radius: 5px;
    font-family: var(--mono);
    font-size: calc(10px * var(--ui-scale));
    font-weight: 600;
    color: var(--faint);
    background: var(--well);
  }
  .ttl-badge.warm {
    color: var(--you);
    background: color-mix(in oklab, var(--you) 15%, var(--well));
  }
  .m2-bar-wrap {
    position: relative;
    padding-bottom: 16px;
  }
  .m2-track {
    position: relative;
    height: 26px;
    background: var(--well);
    border-radius: 8px;
    overflow: hidden;
    display: flex;
    gap: 2px;
    padding: 2.5px;
    cursor: pointer;
  }
  .m2-track > .seg {
    height: 100%;
    min-width: 2px;
    border-radius: 5.5px;
    transition: width 200ms cubic-bezier(0.22, 1, 0.36, 1), filter 120ms ease, opacity 120ms ease;
  }
  .m2-track.has-hover > .seg {
    opacity: 0.42;
  }
  .m2-track.has-hover > .seg.active {
    opacity: 1;
    filter: brightness(1.15);
  }
  .compact-zone {
    position: absolute;
    top: 2.5px;
    right: 2.5px;
    bottom: 2.5px;
    border-left: 1.5px dashed color-mix(in oklab, var(--danger) 80%, transparent);
    background: repeating-linear-gradient(
      -45deg,
      color-mix(in oklab, var(--danger) 15%, transparent) 0 3.5px,
      transparent 3.5px 7px
    );
    border-radius: 0 5.5px 5.5px 0;
    pointer-events: none;
    transition: opacity 160ms ease, transform 200ms cubic-bezier(0.22, 1, 0.36, 1);
  }
  .m2-track.has-hover .compact-zone {
    opacity: 0;
    transform: translateX(18px);
  }
  .m2-status {
    position: absolute;
    left: 0;
    bottom: 0;
    font-family: var(--mono);
    font-size: calc(10px * var(--ui-scale));
  }
  .compact-lbl {
    position: absolute;
    bottom: 0;
    transform: translateX(-50%);
    font-family: var(--mono);
    font-size: calc(10px * var(--ui-scale));
    font-weight: 600;
    color: var(--danger);
    transition: opacity 140ms ease;
  }
  .compact-lbl.hidden {
    opacity: 0;
  }
  .pane {
    position: absolute;
    bottom: calc(100% + 8px);
    left: 0;
    z-index: 20;
    width: min(356px, calc(100vw - 24px));
    background: var(--surface);
    border-radius: 14px;
    box-shadow: var(--shadow-lg);
  }
  .pane.down {
    top: calc(100% + 6px);
    bottom: auto;
  }
  .pending {
    margin: 0;
    padding: 6px 12px 10px;
    color: var(--muted);
    font-size: calc(12px * var(--ui-scale));
  }
  .pending button {
    color: var(--text);
    font: inherit;
    background: var(--field);
    border: 0;
    border-radius: 4px;
    cursor: pointer;
  }
  .problem {
    margin: 0;
    padding: 0 12px 10px;
    color: var(--danger);
    font-size: calc(11.5px * var(--ui-scale));
  }
</style>
