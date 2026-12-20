<!--
  A picture to post: a share card (ui/parts/share-card.ts) drawn in the page's own
  colours, shown as a preview, with a button to save it as a PNG and one to
  copy it where the browser can put pictures on the clipboard. Nothing leaves
  the browser. The preview is an image named by `label`.
-->
<script lang="ts">
  import { announce } from '../foundation/announce';
  import {
    SHARE_HEIGHT,
    SHARE_WIDTH,
    drawShareCard,
    shareCardPng,
    type ShareCardSpec,
  } from './share-card';
  import Button from './Button.svelte';

  let {
    spec,
    label,
    filename,
    text,
  }: {
    spec: ShareCardSpec;
    /** What the picture shows, in words: its alt text. */
    label: string;
    filename: string;
    /** Words copied beside the picture, and alone where pictures cannot be. */
    text?: string;
  } = $props();

  let root: HTMLElement;
  let canvas: HTMLCanvasElement;
  let status = $state('');
  let busy = $state(false);

  // Drawn again when the theme or the palette changes under it.
  $effect(() => {
    const shown = spec;
    const draw = () => drawShareCard(canvas, shown, 1, root);
    draw();
    const watch = new MutationObserver(draw);
    watch.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ['data-theme', 'style'],
    });
    return () => watch.disconnect();
  });

  const picturesCopy =
    typeof ClipboardItem !== 'undefined' && !!navigator.clipboard?.write;
  const wordsCopy = $derived(
    !!text && typeof navigator !== 'undefined' && !!navigator.clipboard,
  );

  function say(words: string) {
    status = words;
    announce(words);
  }

  async function save() {
    busy = true;
    try {
      const url = URL.createObjectURL(await shareCardPng(spec, root));
      const link = Object.assign(document.createElement('a'), {
        href: url,
        download: filename,
      });
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 10_000);
      say('saved ✧');
    } catch (error) {
      say(String((error as Error).message ?? error));
    } finally {
      busy = false;
    }
  }

  async function copy() {
    const picture = () => shareCardPng(spec, root);
    const attempts: (() => Promise<void>)[] = [];
    if (picturesCopy) {
      if (text)
        attempts.push(() =>
          navigator.clipboard.write([
            new ClipboardItem({
              'image/png': picture(),
              'text/plain': new Blob([text], { type: 'text/plain' }),
            }),
          ]),
        );
      attempts.push(() =>
        navigator.clipboard.write([
          new ClipboardItem({ 'image/png': picture() }),
        ]),
      );
    }
    for (const attempt of attempts) {
      try {
        await attempt();
        return say('copied ✧');
      } catch {
        // The next attempt asks for less.
      }
    }
    if (text && navigator.clipboard) {
      try {
        await navigator.clipboard.writeText(text);
        return say(
          'copied the words; this browser keeps pictures off the clipboard',
        );
      } catch {
        // Said below.
      }
    }
    say('this browser won’t copy it; save the picture instead');
  }
</script>

<div class="share-card" bind:this={root}>
  <div class="preview" role="img" aria-label={label}>
    <canvas
      bind:this={canvas}
      width={SHARE_WIDTH}
      height={SHARE_HEIGHT}
      aria-hidden="true"
    ></canvas>
  </div>
  <div class="actions">
    <Button variant="primary" icon="arrow-down" {busy} onclick={save}>
      save picture
    </Button>
    {#if picturesCopy || wordsCopy}
      <Button icon="copy" onclick={copy}>copy</Button>
    {/if}
    <p class="status" aria-hidden="true">{status}</p>
  </div>
</div>

<style>
  .share-card {
    display: grid;
    gap: var(--space-5);
    min-width: 0;
  }
  canvas {
    display: block;
    width: 100%;
    height: auto;
    aspect-ratio: 1200 / 675;
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
    align-items: center;
  }
  .status {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
</style>
