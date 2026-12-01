<script lang="ts">
  import layers2 from './navigation-icons/layers-2.svg?url';
  import blocks from './navigation-icons/blocks.svg?url';
  import palette from './navigation-icons/palette.svg?url';
  import panelsTopLeft from './navigation-icons/panels-top-left.svg?url';
  import bell from './navigation-icons/bell.svg?url';
  import drama from './navigation-icons/drama.svg?url';
  import link from './navigation-icons/link.svg?url';

  const icons: Record<string, string> = {
    accounts: layers2,
    'extension-directory': blocks,
    appearance: palette,
    layout: panelsTopLeft,
    notifications: bell,
    personas: drama,
    pairing: link,
  };
  let { name }: { name: keyof typeof icons } = $props();
</script>

<span aria-hidden="true" style:--icon={'url("' + (icons[name] ?? blocks) + '")'}
></span>

<style>
  span {
    flex: none;
    width: 16px;
    height: 16px;
    background: currentColor;
    mask: var(--icon) center / contain no-repeat;
    opacity: 0.8;
  }
</style>
