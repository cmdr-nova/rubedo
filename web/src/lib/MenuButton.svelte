<script lang="ts">
  import type { Snippet } from 'svelte';
  import Menu from './Menu.svelte';
  import Button from './ui/parts/Button.svelte';

  // A title-bar icon that lists things: the session's background jobs, the
  // artifacts it made, the agents it started. The list closes on a pick, a click elsewhere or Escape;
  // `up` opens it above the icon, for the phone's composer; `inline` renders the list
  // straight into the body of an undocked chip window. `grow` lets rows several lines
  // tall fill the room the window gives, where other lists stop at 360px and scroll.
  // The trigger is a quiet small button, square while it shows only an icon;
  // `up` also gives it the composer chips' regular weight and spacing.
  let {
    label,
    count = 0,
    live = false,
    up = false,
    inline = false,
    grow = false,
    open = $bindable(false),
    icon,
    children,
  }: {
    label: string;
    count?: number;
    live?: boolean;
    up?: boolean;
    inline?: boolean;
    grow?: boolean;
    open?: boolean;
    icon: Snippet;
    children: Snippet;
  } = $props();
  let element = $state<HTMLElement>();
</script>

{#if inline}
  <ul class="list inline nowheel holds-wheel">
    {@render children()}
  </ul>
{:else}
  <span
    class="menu nodrag"
    class:open
    class:live
    class:chip={up}
    bind:this={element}
  >
    <Button
      type="button"
      variant="ghost"
      size="sm"
      class="trigger"
      aria-haspopup="true"
      aria-expanded={open}
      aria-label={label}
      title={label}
      onclick={() => (open = !open)}
    >
      {@render icon()}
      {#if count}<span class="count">{count}</span>{/if}
    </Button>
    <Menu
      bind:open
      host={element}
      {label}
      as="ul"
      role="list"
      {up}
      start={up}
      {grow}
    >
      {@render children()}
    </Menu>
  </span>
{/if}

<style>
  .menu {
    position: relative;
    display: inline-flex;
  }
  .menu.open {
    z-index: 30;
  }
  /* the icon keeps its square inset on both sides, so a count does not widen
     the ink gap to the next button; an icon alone makes the button square */
  .menu :global(.trigger:has(> svg)) {
    --inset: calc((var(--h) - 14px) / 2);
    padding-inline: var(--inset);
  }
  .menu :global(.trigger:has(> svg:only-child)) {
    width: var(--h);
    padding: 0;
  }
  .menu :global(.trigger > svg) {
    --icon: 14px;
  }
  .menu.live :global(.trigger) {
    color: var(--accent);
  }
  /* in the composer's toolbar it reads as one of the composer's chips */
  .menu.chip :global(.trigger) {
    gap: var(--space-3);
    line-height: 1;
  }
  .menu.chip :global(.trigger[aria-expanded='true']) {
    background: var(--hover);
  }
  /* a count is a fact, not a label: regular weight */
  .count {
    font-weight: var(--weight-regular);
    font-variant-numeric: tabular-nums;
  }
  /* Alone on a canvas the list is as tall as itself, up to a cap; in a tile or a group it fills its place. */
  :global(.window-slot[data-place='canvas']) .list.inline {
    max-height: 280px;
  }
  .list.inline {
    display: grid;
    flex: 1 1 auto;
    align-content: start;
    gap: 1px;
    min-height: 0;
    margin: 0;
    padding: var(--space-2) var(--space-3) var(--space-4);
    overflow-y: auto;
    overscroll-behavior: contain;
    font-size: calc(var(--type-md) * var(--ui-scale));
    list-style: none;
    --rows-ground: var(--surface);
  }
  /* the pane styles its rows; the inline list draws the same row */
  .list :global(li > button) {
    width: 100%;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .list :global(li > button:hover:not(:disabled)) {
      background: var(--hover);
    }
  }
  .list :global(li > button:focus-visible) {
    background: var(--hover);
    outline: var(--ring);
    outline-offset: -2px;
  }
  .menu :global(.menu-pane li > button),
  .list :global(li > button) {
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto auto;
    align-items: baseline;
    gap: var(--space-5);
  }
  :is(.menu, .list) :global(.when) {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
</style>
