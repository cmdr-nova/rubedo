<!--
  A few choices on one track: pick one. A radiogroup with roving focus, so the
  arrows move and choose and Tab enters at the chosen option. Views of one
  thing use the same track as tabs.
-->
<script lang="ts" generics="T extends string">
  import Icon from '../foundation/Icon.svelte';
  import type { IconName } from '../foundation/icons';

  let {
    options,
    value = $bindable(),
    label,
    size = 'md',
    disabled = false,
    title,
    describedby,
  }: {
    options: { value: T; label: string; icon?: IconName }[];
    value: T;
    label: string;
    size?: 'sm' | 'md';
    /** The whole track; `title` can say why. */
    disabled?: boolean;
    title?: string;
    /** Ids of the help that describes the group, such as a Field's. */
    describedby?: string;
  } = $props();

  function move(event: KeyboardEvent, index: number) {
    const rtl =
      getComputedStyle(event.currentTarget as Element).direction === 'rtl';
    const step = {
      ArrowRight: rtl ? -1 : 1,
      ArrowLeft: rtl ? 1 : -1,
      ArrowDown: 1,
      ArrowUp: -1,
    }[event.key];
    if (!step) return;
    event.preventDefault();
    const next = (index + step + options.length) % options.length;
    value = options[next].value;
    (
      (event.currentTarget as HTMLElement).parentElement?.children[
        next
      ] as HTMLElement
    )?.focus();
  }
</script>

<div
  class="segmented"
  role="radiogroup"
  aria-label={label}
  aria-describedby={describedby}
  aria-disabled={disabled || undefined}
  {title}
  data-size={size}
>
  {#each options as option, index (option.value)}
    <button
      type="button"
      role="radio"
      aria-checked={option.value === value}
      tabindex={option.value === value ? 0 : -1}
      {disabled}
      onclick={() => (value = option.value)}
      onkeydown={(event) => move(event, index)}
    >
      {#if option.icon}<Icon name={option.icon} />{/if}{option.label}
    </button>
  {/each}
</div>

<style>
  .segmented {
    display: inline-flex;
    gap: var(--space-1);
    height: var(--h-md);
    padding: var(--space-1);
    background: var(--field);
    border-radius: var(--r-md);
    box-shadow: var(--sunk);
  }
  button {
    display: inline-flex;
    align-items: center;
    gap: var(--space-3);
    height: 100%;
    padding: 0 10px;
    color: var(--muted);
    font: inherit;
    font-weight: var(--weight-medium);
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  button:hover {
    color: var(--text);
  }
  button[aria-checked='true'] {
    color: var(--text);
    background: var(--raised);
    box-shadow: var(--rise);
  }
  button:focus-visible {
    outline-offset: 0;
  }
  .segmented[data-size='sm'] {
    height: var(--h-sm);
    padding: 2px;
  }
  .segmented[data-size='sm'] button {
    padding: 0 8px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    border-radius: var(--r-xs);
  }
  @media (forced-colors: active) {
    button[aria-checked='true'] {
      outline: 2px solid Highlight;
      outline-offset: -2px;
    }
  }
</style>
