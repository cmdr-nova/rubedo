<script lang="ts">
  import { dismissal, floating } from './popover';
  import {
    effortName,
    effortChoices,
    nameCase,
    effectiveEffort,
    profileOverride,
    choiceForLevel,
  } from './modelEffort';

  let {
    efforts,
    value,
    onpick,
    defaultEffort = null,
    profileEffort = null,
    defaultEffortSource = null,
    profileName = null,
  }: {
    efforts: string[];
    value: string | null;
    onpick: (effort: string) => void;
    defaultEffort?: string | null;
    profileEffort?: string | null;
    defaultEffortSource?: string | null;
    profileName?: string | null;
  } = $props();

  let open = $state(false);
  let host = $state<HTMLElement>();
  let pane = $state<HTMLElement>();
  let trigger = $state<HTMLButtonElement>();
  const inherited = $derived(profileOverride(profileEffort));
  const choices = $derived(
    effortChoices(efforts, value, defaultEffort, profileEffort),
  );
  const effective = $derived(
    effectiveEffort(value, defaultEffort, profileEffort),
  );
  const follows = $derived(value === 'inherit' || value === 'default');
  const usesAdapterDefault = $derived(
    (value === 'default' || !inherited) && defaultEffortSource === 'albedo',
  );
  const unsupported = $derived(
    !!effective &&
      !efforts.includes(effective) &&
      !(follows && usesAdapterDefault),
  );
  const defaultLevel = $derived(
    effectiveEffort(
      value === 'default' ? 'default' : 'inherit',
      defaultEffort,
      profileEffort,
    ),
  );
  const selected = $derived(
    effective ?? (value === null ? 'previous' : 'inherit'),
  );
  const focusedLevel = $derived(
    choices.includes(selected) ? selected : choices[0],
  );
  const source = $derived(
    value !== 'default' && inherited
      ? (profileName ?? 'profile')
      : defaultEffortSource === 'albedo'
        ? 'albedo fallback'
        : 'model',
  );
  const label = $derived(
    value === null
      ? nameCase('Previous setting')
      : effective
        ? effortName(effective)
        : nameCase('Provider default'),
  );

  $effect(() =>
    open
      ? dismissal(
          (target) => !!host?.contains(target),
          () => (open = false),
        )
      : undefined,
  );
  $effect(() => {
    if (open)
      queueMicrotask(() =>
        pane?.querySelector<HTMLButtonElement>('[tabindex="0"]')?.focus(),
      );
  });
  function pick(level: string) {
    onpick(choiceForLevel(level, value, defaultEffort, profileEffort));
    close();
  }
  function close() {
    open = false;
    queueMicrotask(() => trigger?.focus({ preventScroll: true }));
  }
  function keys(event: KeyboardEvent) {
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      close();
      return;
    }
    if (!['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) return;
    event.preventDefault();
    event.stopPropagation();
    const rows = [
      ...(pane?.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]') ??
        []),
    ];
    const index = rows.indexOf(document.activeElement as HTMLButtonElement);
    const next =
      event.key === 'Home'
        ? 0
        : event.key === 'End'
          ? rows.length - 1
          : (index + (event.key === 'ArrowDown' ? 1 : -1) + rows.length) %
            rows.length;
    rows[next]?.focus();
  }
</script>

<span class="reasoning nodrag" bind:this={host} class:open>
  <button
    type="button"
    class="word"
    bind:this={trigger}
    class:problem={unsupported}
    class:override={!follows && value !== null}
    aria-label={`Reasoning level: ${label}${follows ? `, default from ${source}` : ''}`}
    aria-haspopup="menu"
    aria-expanded={open}
    onclick={() => (open = !open)}
  >
    {label}
  </button>
  {#if open}
    <div
      class="level-menu nowheel holds-wheel"
      bind:this={pane}
      popover="manual"
      {@attach floating(host)}
      role="menu"
      tabindex="-1"
      aria-label="reasoning level"
      onkeydown={keys}
    >
      {#if value === null}<p class="notice">
          previous setting · choose a level to change it
        </p>{/if}
      {#each choices as level (level)}
        <button
          type="button"
          role="menuitemradio"
          tabindex={focusedLevel === level ? 0 : -1}
          aria-checked={selected === level}
          class="level"
          class:selected={selected === level}
          onclick={() => pick(level)}
        >
          <span
            >{level === 'inherit'
              ? nameCase('Provider default')
              : effortName(level)}</span
          >
          <span class="annotation"
            >{level === 'inherit'
              ? 'Level not reported'
              : !efforts.includes(level) &&
                  !(level === defaultLevel && usesAdapterDefault)
                ? 'Unsupported'
                : level === defaultLevel
                  ? `Default from ${source}`
                  : ''}</span
          >
        </button>
      {/each}
    </div>
  {/if}
</span>

<style>
  .reasoning {
    position: relative;
    display: inline-flex;
    min-width: 0;
  }
  .reasoning.open {
    z-index: 35;
  }
  .word {
    padding: 5px 4px;
    color: var(--text);
    font: inherit;
    font-size: calc(12px * var(--ui-scale));
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: 4px;
    cursor: pointer;
  }
  .word:hover,
  .word[aria-expanded='true'] {
    color: var(--accent);
  }
  .word.override {
    color: var(--accent);
  }
  .word.problem {
    color: var(--danger);
  }
  .level-menu {
    position: fixed;
    inset: auto;
    margin: 0;
    border: 0;
    width: max-content;
    min-width: 200px;
    max-width: calc(100vw - 24px);
    padding: 6px;
    color: var(--text);
    background: var(--surface);
    border-radius: 10px;
    box-shadow: var(--shadow-raised);
  }
  .level {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 24px;
    width: 100%;
    padding: 9px 10px;
    color: var(--text);
    font: inherit;
    font-size: calc(13px * var(--ui-scale));
    background: none;
    border: 0;
    border-radius: 7px;
    cursor: pointer;
    text-align: left;
  }
  .level:hover {
    background: var(--hover);
  }
  .level.selected {
    color: var(--accent);
    background: color-mix(in oklab, var(--accent) 15%, var(--surface));
  }
  .annotation {
    color: var(--muted);
    font-size: calc(11px * var(--ui-scale));
  }
  .notice {
    margin: 0;
    padding: 6px 10px;
    color: var(--muted);
    font-size: 12px;
  }
  @media (max-width: 760px) {
    .word {
      min-height: 44px;
    }
    .level-menu {
      position: fixed;
      inset: auto 12px 12px;
      width: auto;
      max-width: none;
      padding: 12px;
      border-radius: 18px;
      z-index: 50;
    }
    .level {
      min-height: 48px;
      font-size: 15px;
    }
  }
</style>
