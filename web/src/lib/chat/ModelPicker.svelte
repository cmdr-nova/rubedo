<script lang="ts">
  import { untrack } from 'svelte';
  import { MediaQuery } from 'svelte/reactivity';
  import { models, profiles, type Model, type Session } from '../api';
  import {
    effortName,
    effectiveEffort,
    modelName,
    profileOverride,
  } from '../modelEffort';
  import { prefs } from '../prefs.svelte';
  import { settingsRevisions } from '../settings/revisions.svelte';
  import EffortBar from '../EffortBar.svelte';
  import { busy } from '../live.svelte';
  import ModelChoice from '../ModelChoice.svelte';
  import ProviderIcon, { iconFor } from '../settings/ProviderIcon.svelte';
  import {
    acquireModelChoice,
    type ModelChoiceBinding,
  } from './model-choice-state.svelte';
  import { dismissal, fit, fitted, keepFocus } from '../popover';

  // The composer's model and reasoning words share one session-bound save lane.
  // Each opens its own picker.
  // When picked while the session is busy, the choice is queued for the next
  // turn and applied as soon as the turn finishes.
  let {
    session,
    down = false,
    inline = false,
  }: {
    session: Session;
    /** Opens the pane below the chip (window title bar, phone top bar) rather than above it. */
    down?: boolean;
    /** In the undocked model window's body: renders the model selector and effort bar directly. */
    inline?: boolean;
  } = $props();
  const narrow = new MediaQuery('(max-width: 760px)');
  let open = $state(false);
  let sheet = $state<HTMLDialogElement>();
  let modelButton = $state<HTMLButtonElement>();
  let profile = $state<string | null>(null);
  let model = $state<string | null>(null);
  let effort = $state<string | null>(null);
  let cyberAccess = $state<string | null>(null);
  // Docked and undocked pickers share one session-bound save lane.
  let binding = $state.raw<ModelChoiceBinding | null>(null);
  let popupScope: object = {};
  let picker = $state<HTMLElement>();
  let pane = $state<HTMLElement>();
  let tipEl = $state<HTMLElement>();
  let hoveredPill = $state(false);

  const pickerSessionId = $derived(session.id);
  const queue = $derived(
    binding?.sessionId === pickerSessionId ? binding.lane.queue : null,
  );
  const queued = $derived(queue?.pending?.choice ?? null);
  const problem = $derived(queue?.problem ?? '');
  const shownProfile = $derived(
    queued ? queued.provider_profile : session.provider_profile,
  );
  const shownModel = $derived(queued ? queued.model : session.model);
  const shownEffort = $derived(queued ? queued.effort : session.effort);
  const shownCyber = $derived(
    queued ? (queued.cyber_access ?? null) : (session.cyber_access ?? null),
  );

  $effect(() => {
    const sessionId = pickerSessionId;
    const next = untrack(() => acquireModelChoice(sessionId, busy(session)));
    binding = next;
    untrack(() => {
      [profile, model, effort, cyberAccess] = [
        session.provider_profile,
        session.model,
        session.effort,
        session.cyber_access ?? null,
      ];
      popupScope = {};
      open = false;
    });
    return () => next.release();
  });

  $effect(() => {
    const current = binding;
    const working = busy(session);
    if (current?.sessionId === session.id)
      untrack(() => current.observe(working));
  });

  // Read the active profile's catalog for its names, levels, and defaults.
  let modelEfforts = $state<{
    profile: string;
    byModel: Map<string, Model>;
    profileEffort: string | null;
    icon: string;
    revision: string;
  } | null>(null);

  $effect(() => {
    const prof = shownProfile;
    const revision = settingsRevisions.providers ?? '';
    if (
      !prof ||
      (modelEfforts?.profile === prof && modelEfforts.revision === revision)
    )
      return;
    const controller = new AbortController();
    Promise.all([models(prof), profiles()])
      .then(([list, found]) => {
        if (controller.signal.aborted) return;
        const provider = found.profiles.find((p) => p.id === prof);
        modelEfforts = {
          icon: provider ? iconFor(provider) : '',
          profile: prof,
          revision,
          byModel: new Map(list.map((m) => [m.id, m])),
          profileEffort: provider?.effort ?? null,
        };
      })
      .catch(() => {});
    return () => controller.abort();
  });

  const modelLabel = $derived.by(() => {
    if (!shownModel) return 'model';
    const found =
      modelEfforts?.profile === shownProfile
        ? modelEfforts.byModel.get(shownModel)
        : undefined;
    return found ? modelName(found) : shownModel;
  });

  const knownEfforts = $derived(
    (shownModel && modelEfforts?.profile === shownProfile
      ? modelEfforts.byModel.get(shownModel)?.efforts.map((e) => e.id)
      : undefined) ?? [],
  );

  const defaultEffort = $derived(
    shownModel && modelEfforts?.profile === shownProfile
      ? (modelEfforts.byModel.get(shownModel)?.default_effort ?? null)
      : null,
  );
  const profileEffort = $derived(
    modelEfforts?.profile === shownProfile ? modelEfforts.profileEffort : null,
  );
  const effectiveLevel = $derived(
    effectiveEffort(shownEffort, defaultEffort, profileEffort),
  );
  const effortSource = $derived(
    shownEffort === 'inherit' && profileOverride(profileEffort)
      ? `from ${shownProfile} profile`
      : shownEffort === 'inherit' || shownEffort === 'default'
        ? 'model default'
        : 'session override',
  );
  const effortLevelLabel = $derived(
    effectiveLevel ? effortName(effectiveLevel) : 'Provider default',
  );
  const effortLabel = $derived(
    shownEffort === null
      ? 'Previous setting'
      : `${effortLevelLabel} · ${effortSource}`,
  );

  const label = $derived(
    [
      shownModel ?? 'model',
      session.fast ? 'Fast mode on' : null,
      shownCyber === 'daybreak_blue' ? 'Daybreak Blue selected' : null,
      effortLabel,
      queued
        ? problem
          ? 'model choice not saved'
          : 'queued for next turn'
        : null,
      problem || null,
    ]
      .filter(Boolean)
      .join(' · '),
  );

  function show() {
    [profile, model, effort, cyberAccess] = [
      shownProfile,
      shownModel,
      shownEffort,
      shownCyber,
    ];
    popupScope = {};
    // Blur the composer before opening a phone sheet. Native dialog focus then
    // returns to this button rather than reopening the keyboard on dismissal.
    if (narrow.current) modelButton?.focus({ preventScroll: true });
    open = !open;
  }

  $effect(() => {
    if (!hoveredPill || open || inline) return;
    queueMicrotask(() => tipEl && fit(tipEl));
  });

  // Before the pane takes the focus, so closing it gives the chip its focus back.
  $effect.pre(() => {
    if (open) return keepFocus();
  });

  $effect(() => {
    if (!open || narrow.current) return;
    return dismissal(
      (target) => !!pane?.contains(target) || !!target.closest('.model-chip'),
      () => (open = false),
    );
  });

  $effect(() => {
    const dialog = sheet;
    if (!open || !narrow.current || !dialog) return;
    dialog.showModal();
    // Safari's keyboard resizes and pans the visual viewport, not the layout
    // viewport used by fixed elements and dvh.
    const viewport = window.visualViewport;
    const fitSheet = () => {
      dialog.style.setProperty(
        '--sheet-height',
        `${viewport?.height ?? innerHeight}px`,
      );
      dialog.style.setProperty('--sheet-top', `${viewport?.offsetTop ?? 0}px`);
    };
    fitSheet();
    viewport?.addEventListener('resize', fitSheet);
    viewport?.addEventListener('scroll', fitSheet);
    return () => {
      viewport?.removeEventListener('resize', fitSheet);
      viewport?.removeEventListener('scroll', fitSheet);
      dialog.close();
    };
  });

  function save(
    nextProfile: string | null,
    nextModel: string | null,
    nextEffort: string | null,
    nextCyber: string | null,
    closeAfter: boolean,
  ) {
    const current = binding;
    if (!current || current.sessionId !== session.id) return;
    const scope = popupScope;
    current.observe(busy(session));
    current.choose(
      {
        provider_profile: nextProfile,
        model: nextModel,
        effort: nextEffort,
        cyber_access: nextCyber as 'daybreak_blue' | null,
      },
      closeAfter,
      () => {
        if (binding === current && popupScope === scope) open = false;
      },
    );
    if (closeAfter && busy(session)) open = false;
  }

  function retry() {
    const current = binding;
    if (!current || current.sessionId !== session.id) return;
    current.observe(busy(session));
    current.retry();
  }
</script>

{#snippet providerMark()}
  {#if modelEfforts?.profile === shownProfile && modelEfforts.icon}
    <ProviderIcon
      name={modelEfforts.icon}
      label={shownProfile ?? ''}
      size={14}
      bare
    />
  {/if}
{/snippet}

{#snippet fastIndicator()}
  {#if session.fast}
    <span class="fast-indicator" title="Fast mode on" aria-hidden="true">
      <svg
        viewBox="0 0 24 24"
        width="13"
        height="13"
        fill="none"
        stroke="currentColor"
        stroke-width="1.8"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <path d="m13 2-9 12h7l-1 8 10-12h-7z" />
      </svg>
    </span>
  {/if}
{/snippet}

{#snippet choiceContent()}
  <ModelChoice
    bind:profile
    bind:model
    bind:effort
    bind:cyberAccess
    sessionId={session.id}
    currentCyberAccess={shownCyber}
    currentProfile={shownProfile}
    currentModel={shownModel}
    autofocus={!narrow.current}
    showReasoning={false}
    onpick={(p, m, e, c) => save(p, m, e, c, true)}
    oneffort={(e) => save(profile, model, e, cyberAccess, false)}
  />
  {#if profileOverride(profileEffort)}
    <details class="session-details">
      <summary>session details</summary>
      <p>
        {shownProfile}'s reasoning default is {effortName(
          profileOverride(profileEffort)!,
        )}
      </p>
      <button
        type="button"
        onclick={() =>
          save(
            shownProfile,
            shownModel,
            shownEffort === 'default' ? 'inherit' : 'default',
            shownCyber,
            true,
          )}
      >
        {shownEffort === 'default'
          ? 'follow profile default'
          : 'use model default for this session'}
      </button>
    </details>
  {/if}
  {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
  {#if queued && !queue?.inflight}
    <p class="pending">
      {problem
        ? 'Model choice not saved.'
        : 'Model choice queued for the next idle turn.'}
      <button type="button" onclick={retry}>Retry</button>
    </p>
  {/if}
{/snippet}

{#snippet choicePane()}
  {#if open}
    {#if narrow.current}
      <dialog
        class="model-sheet nowheel holds-wheel"
        bind:this={sheet}
        aria-label="model for this session"
        onclose={() => (open = false)}
        oncancel={(event) => {
          event.preventDefault();
          open = false;
        }}
        onclick={(event) => {
          if (event.target === event.currentTarget) open = false;
        }}
      >
        <header>
          <h2>model</h2>
          <button
            type="button"
            aria-label="close model selector"
            onclick={() => (open = false)}>×</button
          >
        </header>
        <div class="sheet-content">{@render choiceContent()}</div>
      </dialog>
    {:else}
      <div
        class="pane nowheel holds-wheel"
        class:down
        bind:this={pane}
        {@attach fitted(!down)}
        role="dialog"
        aria-label="model for this session"
      >
        {@render choiceContent()}
      </div>
    {/if}
  {/if}
{/snippet}

{#if inline}
  <div
    class="picker inline-model nodrag"
    class:open
    bind:this={picker}
    role="group"
  >
    <div class="inline-controls">
      <div class="model-pick-wrap">
        <button
          type="button"
          class="model-pick-row model-chip"
          bind:this={modelButton}
          aria-haspopup="true"
          aria-expanded={open}
          aria-label={label}
          onclick={show}
        >
          <span class="mp-left">
            {@render providerMark()}
            <span class="mp-name">{modelLabel}</span>
            {@render fastIndicator()}
            {#if shownCyber === 'daybreak_blue'}<span class="blue-indicator"
                >Blue</span
              >{/if}
            {#if shownProfile}
              <span class="mp-prof">{shownProfile}</span>
            {/if}
          </span>
          <span class="mp-chev" aria-hidden="true">▾</span>
        </button>
        {@render choicePane()}
      </div>
      {#if shownModel}
        <EffortBar
          efforts={knownEfforts}
          value={shownEffort}
          {defaultEffort}
          defaultEffortSource={shownModel &&
          modelEfforts?.profile === shownProfile
            ? modelEfforts.byModel.get(shownModel)?.default_effort_source
            : null}
          {profileEffort}
          profileName={shownProfile}
          onpick={(opt) =>
            save(shownProfile, shownModel, opt, shownCyber, false)}
        />
      {/if}
      {#if problem && !open}<p class="problem">{problem}</p>{/if}
    </div>
  </div>
{:else}
  <span
    class="picker nodrag"
    class:down
    class:ids={prefs.modelNames === 'ids'}
    class:queued={!!queued && !problem}
    class:open
    class:hovered={hoveredPill && !open}
    bind:this={picker}
    role="group"
    onmouseenter={() => (hoveredPill = true)}
    onmouseleave={() => (hoveredPill = false)}
  >
    <button
      type="button"
      class="model-chip"
      bind:this={modelButton}
      aria-haspopup="true"
      aria-expanded={open}
      aria-label={label}
      onclick={show}
    >
      {@render providerMark()}
      <span class="name">{modelLabel}</span>
      {@render fastIndicator()}
      {#if shownCyber === 'daybreak_blue'}<span class="blue-indicator"
          >Blue</span
        >{/if}
      {#if problem}<span class="error-mark" aria-hidden="true">!</span>{/if}
    </button>
    <span class="link" aria-hidden="true"
      >{prefs.modelNames === 'ids' ? ':' : '·'}</span
    >
    <EffortBar
      efforts={knownEfforts}
      value={shownEffort}
      {defaultEffort}
      defaultEffortSource={shownModel && modelEfforts?.profile === shownProfile
        ? modelEfforts.byModel.get(shownModel)?.default_effort_source
        : null}
      {profileEffort}
      profileName={shownProfile}
      onpick={(opt) => save(shownProfile, shownModel, opt, shownCyber, false)}
    />
    <span class="sr" role="status"
      >{queued ? (problem ? 'not saved' : 'applies after this turn') : ''}</span
    >
    {#if !open && (queued || problem || session.fast || shownCyber === 'daybreak_blue')}
      <div class="tip" class:down bind:this={tipEl} role="tooltip">
        {#if queued && !problem}<div>Applies after this turn</div>{/if}
        {#if session.fast}<div>Fast mode on</div>{/if}
        {#if shownCyber === 'daybreak_blue'}<div>
            Daybreak Blue selected
          </div>{/if}
        {#if problem}<div class="tip-problem">{problem}</div>{/if}
      </div>
    {/if}
    {@render choicePane()}
  </span>
{/if}

<style>
  .picker {
    position: relative;
    display: inline-flex;
    align-items: center;
    min-width: 0;
  }

  .link {
    color: var(--muted);
    font-size: calc(12px * var(--ui-scale));
  }
  .picker :global(.word) {
    padding-right: 7px;
    padding-left: 3px;
  }
  .picker.down {
    background: var(--well);
    border-radius: 8px;
  }
  .picker.ids .model-chip {
    padding-right: 0;
  }
  .picker.ids :global(.word) {
    padding-left: 0;
  }
  .picker.ids .link {
    color: var(--text);
  }
  .picker.queued::after {
    content: '';
    position: absolute;
    top: 1px;
    right: 1px;
    width: 5px;
    height: 5px;
    background: var(--accent);
    border-radius: 50%;
    pointer-events: none;
  }
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  .picker.hovered {
    z-index: 15;
  }
  .picker.open {
    z-index: 30;
  }
  .model-chip {
    position: relative;
    display: inline-flex;
    align-items: center;
    gap: 5px;
    height: 26px;
    max-width: 100%;
    padding: 0 3px 0 7px;
    overflow: hidden;
    color: var(--text);
    font: inherit;
    font-size: calc(12px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    line-height: 1;
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: 4px;
    cursor: pointer;
    transition: color 120ms ease;
  }
  .blue-indicator {
    color: var(--accent);
    font-size: calc(10px * var(--ui-scale));
    font-weight: 650;
  }
  .fast-indicator {
    display: inline-flex;
    flex: none;
    align-self: center;
    color: var(--accent);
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
    color: var(--accent);
  }
  .name {
    min-width: 0;
    overflow: hidden;
    line-height: 1.3;
    text-overflow: ellipsis;
  }
  .error-mark {
    color: var(--danger);
    font-weight: 700;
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
    box-shadow:
      0 8px 24px rgb(0 0 0 / 0.26),
      inset 0 0 0 1px color-mix(in oklab, var(--text) 10%, transparent);
    transition:
      opacity 120ms ease,
      visibility 120ms ease;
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
  .picker:hover .tip,
  .model-chip:focus-visible ~ .tip {
    visibility: visible;
    opacity: 1;
  }
  .picker.inline-model {
    display: flex;
    flex-direction: column;
    gap: 8px;
    width: 100%;
    padding: 12px 14px;
    color: var(--text);
    font-size: calc(11.5px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .pane {
    position: absolute;
    bottom: calc(100% + 8px);
    left: 0;
    z-index: 20;
    width: min(400px, calc(100vw - 24px));
    background: var(--surface);
    border-radius: 14px;
    box-shadow: var(--shadow-lg);
  }
  .pane.down {
    top: calc(100% + 6px);
    bottom: auto;
  }
  .session-details {
    padding: 10px 16px;
    border-top: 1px solid color-mix(in oklab, var(--text) 8%, transparent);
    color: var(--muted);
    font-size: calc(12px * var(--ui-scale));
  }
  .session-details summary {
    cursor: pointer;
  }
  .session-details p {
    margin: 8px 0;
  }
  .session-details button {
    padding: 4px 0;
    color: var(--accent);
    font: inherit;
    background: none;
    border: 0;
    cursor: pointer;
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
  .model-sheet {
    --canvas-scale: var(--ui-scale);
    position: fixed;
    inset: auto 0;
    top: calc(var(--sheet-top, 0px) + var(--sheet-height, 100dvh));
    translate: 0 -100%;
    width: 100%;
    max-width: none;
    height: min(640px, calc(var(--sheet-height, 100dvh) - 12px));
    max-height: none;
    margin: 0;
    padding: 0 0 env(safe-area-inset-bottom);
    overflow: hidden;
    overscroll-behavior: contain;
    border: 0;
    border-radius: 18px 18px 0 0;
    color: var(--text);
    background: var(--surface);
    box-shadow: var(--shadow-lg);
    zoom: 1;
  }
  .model-sheet[open] {
    display: flex;
    flex-direction: column;
  }
  .model-sheet::backdrop {
    background: var(--scrim);
  }
  .model-sheet header {
    display: flex;
    flex: none;
    align-items: center;
    justify-content: space-between;
    padding: 6px 12px 0 18px;
  }
  .model-sheet h2 {
    margin: 0;
    font-size: 16px;
    font-weight: 600;
  }
  .model-sheet header button {
    width: 44px;
    height: 44px;
    padding: 0;
    border: 0;
    border-radius: 8px;
    color: var(--text);
    background: none;
    font: inherit;
    font-size: 24px;
    cursor: pointer;
  }
  .sheet-content {
    display: flex;
    flex: 1;
    min-height: 0;
    flex-direction: column;
    overflow: hidden;
  }
  .sheet-content :global(.search-card) {
    flex: 1;
    min-height: 0;
    height: auto;
  }
  @media (max-width: 760px) {
    .model-chip {
      min-height: 44px;
    }
  }
</style>
