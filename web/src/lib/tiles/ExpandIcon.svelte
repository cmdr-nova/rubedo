<script lang="ts">
  // Corners out to fill the board (or the screen) with something, in again to put it back.
  let { expanded, size = 13 }: { expanded: boolean; size?: number } = $props();
</script>

<svg viewBox="0 0 16 16" width={size} height={size} aria-hidden="true">
  <path
    d={expanded
      ? 'M2.5 6H5a1 1 0 0 0 1-1V2.5M13.5 6H11a1 1 0 0 1-1-1V2.5M2.5 10H5a1 1 0 0 1 1 1v2.5M13.5 10H11a1 1 0 0 0-1 1v2.5'
      : 'M6 2.5H3.5a1 1 0 0 0-1 1V6M10 2.5h2.5a1 1 0 0 1 1 1V6M6 13.5H3.5a1 1 0 0 1-1-1V10M10 13.5h2.5a1 1 0 0 0 1-1V10'}
    fill="none"
    stroke="currentColor"
    stroke-width="1.4"
    stroke-linecap="round"
    stroke-linejoin="round"
  />
</svg>
