<script lang="ts">
  import Icon from '../../src/lib/ui/foundation/Icon.svelte';
  import type { IconName } from '../../src/lib/ui/foundation/icons';
  import Sidebar from '../../src/lib/ui/parts/Sidebar.svelte';

  const places: { icon: IconName; label: string }[] = [
    { icon: 'key-round', label: 'providers' },
    { icon: 'plug', label: 'extensions' },
    { icon: 'user', label: 'personas' },
    { icon: 'palette', label: 'appearance' },
    { icon: 'bell', label: 'notifications' },
  ];
  let current = $state('appearance');
</script>

<div class="frame">
  <Sidebar name="guide" label="places" width={200}>
    {#snippet children({ folded })}
      <nav aria-label="places">
        {#each places as place (place.label)}
          <button
            aria-current={current === place.label ? 'page' : undefined}
            aria-label={folded ? place.label : undefined}
            title={folded ? place.label : undefined}
            onclick={() => (current = place.label)}
          >
            <Icon name={place.icon} />
            <span class="fold-hide">{place.label}</span>
          </button>
        {/each}
      </nav>
    {/snippet}
  </Sidebar>
  <div class="page"></div>
</div>

<style>
  .frame {
    display: flex;
    width: min(560px, 100%);
    height: 300px;
    overflow: hidden;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
  .page {
    flex: 1;
  }
  nav {
    display: grid;
    gap: 1px;
  }
  nav button {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    width: 100%;
    min-height: 30px;
    padding: var(--space-2) var(--sidebar-row-px);
    color: var(--text);
    font: inherit;
    text-align: start;
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
  }
  nav button:hover {
    background: var(--hover);
  }
  nav button[aria-current='page'] {
    color: var(--accent);
    background: var(--accent-soft);
  }
  nav button :global(.icon) {
    color: var(--muted);
  }
  nav button[aria-current='page'] :global(.icon) {
    color: var(--accent);
  }
</style>
