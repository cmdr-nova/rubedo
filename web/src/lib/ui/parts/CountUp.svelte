<!--
  A number that counts up to its value when it appears, easing out over about
  a second. Screen readers get the final figure at once, and with reduced
  motion everyone does.
-->
<script lang="ts">
  let {
    value,
    format = (count: number) => Math.round(count).toLocaleString(),
    duration = 1100,
  }: {
    value: number;
    /** Writes a count; it is called with the counts in between too. */
    format?: (count: number) => string;
    duration?: number;
  } = $props();

  let shown = $state(0);
  // Without a window (a server render) there is nothing to animate.
  const still =
    typeof matchMedia !== 'function' ||
    matchMedia('(prefers-reduced-motion: reduce)').matches;

  $effect(() => {
    const target = value;
    if (still) {
      shown = target;
      return;
    }
    const begun = performance.now();
    let frame = requestAnimationFrame(function step(now) {
      const done = Math.min(1, (now - begun) / duration);
      shown = target * (1 - (1 - done) ** 3);
      if (done < 1) frame = requestAnimationFrame(step);
    });
    return () => cancelAnimationFrame(frame);
  });
</script>

<span class="count-up">
  <span aria-hidden="true">{format(still ? value : shown)}</span><span
    class="sr-only"
  >
    {format(value)}
  </span>
</span>

<style>
  .count-up {
    font-variant-numeric: tabular-nums;
  }
</style>
