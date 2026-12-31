<script lang="ts">
  import { traceLink } from './transcript/tracelink.svelte';
  import ConnectorClip from './ConnectorClip.svelte';
  import { connectorOcclusion } from './board/connectorOcclusion';

  // The line between a tool call's bar in a trace and the call in its chat,
  // while either is under the pointer. Both live in windows that scroll and
  // move, so it is measured every frame it shows. A call scrolled out of the
  // chat's view pins the line to the chat's edge, pointing the way.
  let element = $state<SVGSVGElement>();
  let line = $state<
    | (ReturnType<typeof connectorOcclusion> & {
        d: string;
        box: { x: number; y: number; width: number; height: number } | null;
      })
    | null
  >(null);

  function visible(element: Element | null): element is HTMLElement {
    return element instanceof HTMLElement && element.offsetParent !== null;
  }

  $effect(() => {
    const entry = traceLink.entry;
    if (!element || !entry) {
      line = null;
      return;
    }
    const selector = CSS.escape(entry);
    let frame = 0;
    let lastKey = '';
    const draw = () => {
      const bar = document.querySelector(`.trace [data-call="${selector}"]`);
      // The call itself while its stretch is open, else the stretch's line.
      const step = [
        ...document.querySelectorAll(`.chat [data-entry="${selector}"]`),
        ...document.querySelectorAll(
          `.chat [data-tools~="${selector}"] > .head, .chat button[data-tools~="${selector}"]`,
        ),
      ].find(visible);
      const scroller = step?.closest('.scroller');
      let next: typeof line = null;
      if (visible(bar) && step && scroller) {
        const origin = element!.getBoundingClientRect();
        const from = bar.getBoundingClientRect();
        const to = step.getBoundingClientRect();
        const view = scroller.getBoundingClientRect();
        const top = Math.max(view.top, Math.min(view.bottom, to.top));
        const bottom = Math.max(view.top, Math.min(view.bottom, to.bottom));
        const end = {
          x: from.left > to.right ? to.right : to.left,
          y: (top + bottom) / 2,
        };
        const start = {
          x: from.left > to.right ? from.left : from.right,
          y: from.top + from.height / 2,
        };
        const bend =
          Math.max(30, Math.abs(end.x - start.x) / 2) *
          (end.x >= start.x ? 1 : -1);
        next = {
          ...connectorOcclusion(element!.parentElement!, origin),
          d: `M${start.x - origin.left} ${start.y - origin.top} C${start.x + bend - origin.left} ${start.y - origin.top} ${end.x - bend - origin.left} ${end.y - origin.top} ${end.x - origin.left} ${end.y - origin.top}`,
          box:
            bottom > top
              ? {
                  x: to.left - origin.left,
                  y: top - origin.top,
                  width: to.width,
                  height: bottom - top,
                }
              : null,
        };
      }
      const key = next ? JSON.stringify(next) : '';
      if (key !== lastKey) {
        lastKey = key;
        line = next;
      }
      if (line) frame = requestAnimationFrame(draw);
    };
    draw();
    return () => cancelAnimationFrame(frame);
  });
</script>

<svg class="tie" bind:this={element} aria-hidden="true">
  {#if line}
    {#if line.box}<rect
        x={line.box.x - 2}
        y={line.box.y - 1}
        width={line.box.width + 4}
        height={line.box.height + 2}
        rx="6"
      />{/if}
    <ConnectorClip holes={line.holes} lifted={line.lifted}>
      <path d={line.d} />
    </ConnectorClip>
  {/if}
</svg>

<style>
  .tie {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    overflow: visible;
    pointer-events: none;
    z-index: var(--z-tethers);
  }
  path {
    fill: none;
    stroke: var(--accent);
    stroke-width: 1.5;
    stroke-dasharray: 3 4;
    animation: march 600ms linear infinite;
  }
  rect {
    fill: color-mix(in oklab, var(--accent) 10%, transparent);
    stroke: color-mix(in oklab, var(--accent) 55%, transparent);
    stroke-width: 1;
  }
  @keyframes march {
    to {
      stroke-dashoffset: -7;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    path {
      animation: none;
    }
  }
</style>
