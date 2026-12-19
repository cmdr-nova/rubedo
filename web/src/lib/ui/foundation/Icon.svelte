<script lang="ts">
  import { iconNodes, type IconName } from './icons';

  let {
    name,
    size,
    class: className = '',
  }: { name: IconName; size?: number | string; class?: string } = $props();

  const iconSize = $derived(typeof size === 'number' ? `${size}px` : size);
</script>

<svg
  class={`icon ${className}`.trim()}
  viewBox="0 0 24 24"
  fill="none"
  stroke="currentColor"
  stroke-linecap="round"
  stroke-linejoin="round"
  aria-hidden="true"
  style:--icon={iconSize}
>
  {#each iconNodes[name] as node}
    <svelte:element this={node.tag} {...node.attrs} />
  {/each}
</svg>

<style>
  .icon {
    flex: none;
    width: var(--icon, 16px);
    height: var(--icon, 16px);
    stroke-width: var(--stroke, 1.75);
  }
</style>
