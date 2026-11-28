<script lang="ts" module>
  import blocks from './navigation-icons/blocks.svg?url';

  // Extensions without a brand mark: Lucide icons named by extension id
  // (extension-icons/SOURCES.md), drawn as a mask in currentColor.
  const marks = Object.fromEntries(
    Object.entries(
      import.meta.glob('./extension-icons/*.svg', {
        query: '?url',
        import: 'default',
        eager: true,
      }) as Record<string, string>,
    ).map(([path, url]) => [
      path.replace(/^\.\/extension-icons\/|\.svg$/g, ''),
      url,
    ]),
  );
</script>

<script lang="ts">
  import ProviderIcon, { hasMark, iconFor } from './ProviderIcon.svelte';

  /** owner is the extension id; label names it for the fallback. */
  let {
    owner,
    label,
    size = 16,
  }: { owner: string; label: string; size?: number } = $props();
  const brand = $derived(iconFor({ extension: owner }));
</script>

{#if hasMark(brand)}<ProviderIcon
    name={brand}
    {label}
    {size}
    bare
  />{:else}<span
    class="mark"
    aria-hidden="true"
    style:--size={`${size}px`}
    style:--icon={'url("' + (marks[owner] ?? blocks) + '")'}
  ></span>{/if}

<style>
  .mark {
    flex: none;
    width: var(--size);
    height: var(--size);
    background: currentColor;
    mask: var(--icon) center / contain no-repeat;
  }
</style>
