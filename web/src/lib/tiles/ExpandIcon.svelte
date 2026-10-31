<script lang="ts">
  // Arrows out to fill the board with a window or a tile, in again to put it back.
  let { expanded, size = 13 }: { expanded: boolean; size?: number } = $props();
</script>

<svg viewBox="0 0 16 16" width={size} height={size} aria-hidden="true">
  <path d={expanded ? 'M9 3.5V7h3.5M7 12.5V9H3.5M9 7l4-4M7 9l-4 4' : 'M9.5 3H13v3.5M6.5 13H3V9.5M13 3 9 7M3 13l4-4'} fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" />
</svg>
