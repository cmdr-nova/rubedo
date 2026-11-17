<script lang="ts">
  import Menu from './Menu.svelte';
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

  function pick(level: string) {
    onpick(choiceForLevel(level, value, defaultEffort, profileEffort));
    open = false;
  }
</script>

<span class="reasoning nodrag" bind:this={host} class:open>
  <button
    type="button"
    class="word"
    class:problem={unsupported}
    class:override={!follows && value !== null}
    aria-label={`Reasoning level: ${label}${follows ? `, default from ${source}` : ''}`}
    aria-haspopup="menu"
    aria-expanded={open}
    onclick={() => (open = !open)}
  >
    {label}
  </button>
  <Menu bind:open {host} label="reasoning level" float>
    {#if value === null}<p class="notice">
        previous setting · choose a level to change it
      </p>{/if}
    {#each choices as level (level)}
      <button
        type="button"
        role="menuitemradio"
        aria-checked={selected === level}
        class="item"
        onclick={() => pick(level)}
      >
        {level === 'inherit' ? nameCase('Provider default') : effortName(level)}
        <span class="note"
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
  </Menu>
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
  }
</style>
