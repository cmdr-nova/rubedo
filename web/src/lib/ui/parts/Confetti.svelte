<!--
  A shower of little glyphs in the theme's colours over whatever holds it
  (give that a position), falling for a few seconds each time `burst` changes.
  Decoration only: hidden from screen readers, and gone with reduced motion.
-->
<script lang="ts">
  let {
    burst = 0,
    glyphs = ['✧', '♡', '✦', '˚', '✿', '⋆', '·'],
    count = 70,
    seconds = 5,
  }: {
    /** Each new value starts a shower; 0 is none yet. */
    burst?: number;
    glyphs?: string[];
    count?: number;
    seconds?: number;
  } = $props();

  const ROLES = [
    '--accent',
    '--you',
    '--subagent',
    '--peer',
    '--warning',
    '--success',
  ];
  let canvas: HTMLCanvasElement;

  $effect(() => {
    if (!burst || matchMedia('(prefers-reduced-motion: reduce)').matches)
      return;
    const box = canvas.getBoundingClientRect();
    const scale = devicePixelRatio || 1;
    canvas.width = box.width * scale;
    canvas.height = box.height * scale;
    const context = canvas.getContext('2d');
    if (!context) return;
    context.scale(scale, scale);
    const style = getComputedStyle(canvas);
    const colours = ROLES.map((role) =>
      style.getPropertyValue(role).trim(),
    ).filter(Boolean);
    const font = style.getPropertyValue('--sans');
    const bits = Array.from({ length: count }, () => ({
      x: Math.random() * box.width,
      y: -20 - Math.random() * box.height * 0.6,
      fall: 1 + Math.random() * 2.2,
      sway: Math.random() * Math.PI * 2,
      glyph: glyphs[Math.floor(Math.random() * glyphs.length)],
      colour:
        colours[Math.floor(Math.random() * colours.length)] || 'currentColor',
      size: 12 + Math.random() * 12,
    }));
    const begun = performance.now();
    const length = seconds * 1000;
    let frame = requestAnimationFrame(function step(now) {
      const age = now - begun;
      context.clearRect(0, 0, box.width, box.height);
      if (age >= length) return;
      context.globalAlpha = Math.max(0, 1 - age / length);
      for (const bit of bits) {
        bit.y += bit.fall;
        bit.sway += 0.05;
        context.fillStyle = bit.colour;
        context.font = `${bit.size}px ${font}`;
        context.fillText(bit.glyph, bit.x + Math.sin(bit.sway) * 12, bit.y);
      }
      frame = requestAnimationFrame(step);
    });
    return () => {
      cancelAnimationFrame(frame);
      context.clearRect(0, 0, box.width, box.height);
    };
  });
</script>

<canvas class="confetti" bind:this={canvas} aria-hidden="true"></canvas>

<style>
  .confetti {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    pointer-events: none;
  }
</style>
