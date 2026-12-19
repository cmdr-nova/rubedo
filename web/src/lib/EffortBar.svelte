<script lang="ts">
  import Menu from './Menu.svelte';
  import {
    effortName,
    effortChoices,
    nameCase,
    effectiveEffort,
    profileOverride,
    choiceForLevel,
  } from './ui/modelEffort';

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
        <span class="note">
          {level === 'inherit'
            ? 'Level not reported'
            : !efforts.includes(level) &&
                !(level === defaultLevel && usesAdapterDefault)
              ? 'Unsupported'
              : level === defaultLevel
                ? `Default from ${source}`
                : ''}
        </span>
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
  /* One quiet word, like the artifact's model chip, that opens the level menu. */
  .word {
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1;
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .word[aria-expanded='true'] {
    color: var(--text);
    background: var(--hover);
  }
  @media (hover: hover) {
    .word:hover {
      color: var(--text);
      background: var(--hover);
    }
  }
  .word:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .word.problem {
    color: var(--danger);
  }
  .notice {
    margin: 0;
    padding: 6px var(--space-4);
    color: var(--muted);
    font-size: var(--type-sm);
  }
  @media (max-width: 760px) {
    .word {
      min-height: 44px;
    }
  }
</style>
