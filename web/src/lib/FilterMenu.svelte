<script lang="ts">
  import Menu from './Menu.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import Button from './ui/parts/Button.svelte';
  import type { FilterInput } from './sessions/filter-input.svelte';
  import { FILTER_SUGGESTIONS } from './api/session-filter';

  let {
    filter,
    up = false,
    open = $bindable(false),
  }: { filter: FilterInput; up?: boolean; open?: boolean } = $props();

  let host = $state<HTMLElement>();
</script>

<span class="filter-menu" bind:this={host}>
  <Button
    variant="ghost"
    size="sm"
    icon="filter"
    class={filter.hasTyped ? 'typed' : filter.chips.length ? 'active' : ''}
    aria-haspopup="menu"
    aria-expanded={open}
    label="filter options"
    title="filter sessions"
    onclick={() => (open = !open)}
  />

  <Menu bind:open {host} label="filter sessions" {up}>
    {#each FILTER_SUGGESTIONS as item, index (item.token)}
      {#if index > 0 && FILTER_SUGGESTIONS[index - 1].key !== item.key}
        <div class="separator" role="separator"></div>
      {/if}
      {@const checked = filter.effective[item.key] === item.value}
      {@const isDefault =
        checked &&
        filter.defaults?.[item.key] === item.value &&
        filter.activeTyped[item.key] === undefined}
      <button
        type="button"
        class="item"
        role="menuitemcheckbox"
        aria-checked={checked}
        onclick={() => filter.select(item.token)}
      >
        <span class="check-mark"><Icon name="check" /></span>
        <span class="desc-label">{item.description}</span>
        {#if isDefault}<span class="note">default</span>{/if}
      </button>
    {/each}
    {#if filter.hasTyped}
      <div class="separator" role="separator"></div>
      <button
        type="button"
        class="item"
        role="menuitem"
        onclick={() => {
          filter.clear();
          open = false;
        }}
      >
        <Icon name="x" />
        <span class="desc-label">clear typed filters</span>
      </button>
    {/if}
  </Menu>
</span>

<style>
  .filter-menu {
    position: relative;
    display: inline-flex;
    flex: none;
    align-items: center;
  }
  .filter-menu > :global(.btn.active) {
    color: var(--text);
  }
  .filter-menu > :global(.btn.typed) {
    color: var(--accent);
  }
  .desc-label {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .check-mark {
    display: inline-flex;
    flex: none;
    color: var(--accent);
    visibility: hidden;
  }
  .item[aria-checked='true'] .check-mark {
    visibility: visible;
  }
  .note {
    flex: none;
  }
  .separator {
    flex: none;
    height: 1px;
    margin: var(--space-2) var(--space-3);
    background: var(--line);
  }
  @media (max-width: 760px) {
    .filter-menu > :global(.btn) {
      --h: var(--h-md);
    }
  }
</style>
