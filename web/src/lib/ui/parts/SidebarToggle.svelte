<!--
  The button that folds a Sidebar, or opens it when it floats. A Sidebar holds
  its own; a toolbar uses this one when the sidebar folds away entirely.
  `controls` is the sidebar's id; `noun` names what it shows ("show files").
-->
<script lang="ts">
  import Button from './Button.svelte';
  import { sidebarShown, toggleSidebar } from './sidebar-state.svelte';

  let {
    name,
    controls,
    noun = 'sidebar',
    size = 'sm',
  }: {
    name: string;
    controls: string;
    noun?: string;
    size?: 'sm' | 'md';
  } = $props();
  const shown = $derived(sidebarShown(name, controls));
  const label = $derived(`${shown ? 'hide' : 'show'} ${noun}`);
</script>

<span class="toggle">
  <Button
    variant="ghost"
    {size}
    icon="panel-left"
    {label}
    title={label}
    aria-controls={controls}
    aria-expanded={shown}
    onclick={() => toggleSidebar(name, controls)}
  />
</span>

<style>
  .toggle {
    display: contents;
  }
  /* Unlike the artifact's ghost, open stays unfilled: it is the resting state, and a fill would compete with the current row. */
  .toggle
    :global(.btn[data-variant='ghost'][aria-expanded='true']:not(:hover)) {
    color: var(--muted);
    background: transparent;
  }
</style>
