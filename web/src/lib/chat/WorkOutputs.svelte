<!--
  What some steps made that is worth seeing without opening them: artifacts,
  displays, pictures and clips.
-->
<script lang="ts">
  import { daemonMedia, mediaUrl } from './media';
  import { tick, untrack, type Snippet } from 'svelte';
  import { callsIn, type Step } from '../transcript/thread/blocks';
  import {
    displayedIn,
    madeIn,
    picturesOf,
    thumbnailSource,
    type Displayed,
    type Made,
  } from '../transcript/transcript.svelte';
  import { clipKind } from './attachments';
  import Clips from './Clips.svelte';
  import ImageGallery from './ImageGallery.svelte';
  import ArtifactTab from '../ArtifactTab.svelte';
  import Icon from '../ui/foundation/Icon.svelte';

  let {
    steps,
    live,
    owner,
    onartifact,
    ondisplay,
    children,
  }: {
    steps: Step[];
    /** More may come: the pictures follow the newest one. */
    live: boolean;
    /** The session whose steps these are. */
    owner: string;
    onartifact: (made: Made) => void;
    ondisplay?: (shown: Displayed) => void;
    /** The steps themselves, when they are open: after the lines, before the pictures. */
    children?: Snippet;
  } = $props();

  let strip = $state<HTMLElement>();
  let seenPictures = 0;
  let followPictures = true;
  let scrollPictures = false;

  const attached = $derived(callsIn(steps).flatMap(picturesOf));
  const pictures = $derived(attached.filter((item) => !clipKind(item.mime)));
  const clips = $derived(attached.filter((item) => clipKind(item.mime)));

  // Each artifact these steps made or revised, at its newest version, as a
  // line that opens it.
  const made = $derived.by(() => {
    const newest = new Map<string, Made>();
    for (const step of steps)
      if (step.kind === 'tool')
        for (const item of madeIn(step.trace, owner)) newest.set(item.id, item);
    return [...newest.values()];
  });

  // Each block these steps showed with `display()`, in order.
  const displayed = $derived(
    steps.flatMap((step) =>
      step.kind === 'tool' ? displayedIn(step.entry.id, step.trace) : [],
    ),
  );

  $effect(() => {
    const count = pictures.length;
    const isLive = untrack(() => live);
    if (!strip || !count) {
      seenPictures = count;
      scrollPictures = false;
      return;
    }
    const grew = count > seenPictures;
    const initial = seenPictures === 0;
    seenPictures = count;
    if (!grew || (initial && !isLive) || !followPictures) return;
    scrollPictures = true;
    const box = strip;
    tick().then(() => {
      if (box.isConnected && followPictures) box.scrollLeft = box.scrollWidth;
    });
  });

  function onStripScroll() {
    if (!strip) return;
    followPictures =
      strip.scrollWidth - strip.scrollLeft - strip.clientWidth < 24;
  }

  function onImageLoad() {
    if (strip && scrollPictures && followPictures)
      strip.scrollLeft = strip.scrollWidth;
  }
</script>

<div class="outputs">
  {#each made as item (item.id)}
    <div class="artifact-row">
      <button
        class="artifact"
        onclick={() => onartifact(item)}
        title="open {item.title}"
      >
        <Icon name="trace-artifact" size={14} />
        <span class="verb">{item.version === 1 ? 'made' : 'updated'}</span>
        <span class="title">{item.title}</span>
        {#if item.version > 1}<span class="version">v{item.version}</span>{/if}
      </button>
      <ArtifactTab artifact={item} />
    </div>
  {/each}
  {#each displayed as item (`${item.entryId}:${item.index}`)}
    <div class="artifact-row">
      <button
        class="artifact"
        onclick={() => ondisplay?.(item)}
        title="open {item.title}"
      >
        <Icon name="eye" size={14} />
        <span class="verb">displayed</span>
        <span class="title">{item.title}</span>
      </button>
    </div>
  {/each}
  {@render children?.()}
  {#if pictures.length}
    <div class="pictures" bind:this={strip} onscroll={onStripScroll}>
      <ImageGallery {pictures} label="Tool image">
        {#snippet children(open)}
          {#each pictures as picture, index (index)}
            {@const thumb = thumbnailSource(picture)}
            <a
              href={mediaUrl(picture.src) ?? '#'}
              onclick={(event) => open(event, index)}
              onkeydown={(event) => {
                if (event.key === 'Enter') event.stopPropagation();
              }}
              target={mediaUrl(picture.src) ? '_blank' : undefined}
              rel="noopener noreferrer"
              title="Tool image #{index + 1}"
            >
              <img
                src={mediaUrl(thumb.src)}
                srcset={mediaUrl(thumb.src) ? thumb.srcset : undefined}
                {@attach daemonMedia(thumb.src)}
                alt="Tool image #{index + 1}"
                width={picture.width}
                height={picture.height}
                loading="lazy"
                decoding="async"
                onload={onImageLoad}
              />
            </a>
          {/each}
        {/snippet}
      </ImageGallery>
    </div>
  {/if}
  {#if clips.length}
    <Clips {clips} label="Tool clip" />
  {/if}
</div>

<style>
  .outputs {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: var(--space-1);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    line-height: 1.45;
  }
  .outputs:empty {
    display: none;
  }
  .artifact-row {
    display: flex;
    align-items: center;
    width: fit-content;
    max-width: 100%;
    margin-inline: -6px;
  }
  @media (hover: hover) and (pointer: fine) {
    .artifact-row:not(:hover):not(:focus-within) :global(.tab) {
      opacity: 0;
    }
  }
  .artifact {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    min-width: 0;
    padding: 3px 8px 3px 6px;
    color: var(--muted);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .artifact:hover {
    color: var(--text);
    background: var(--hover);
  }
  .artifact :global(.icon) {
    color: var(--accent);
  }
  .artifact .title {
    min-width: 0;
    overflow: hidden;
    color: var(--accent);
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .artifact .version {
    flex: none;
    color: var(--faint);
    font-variant-numeric: tabular-nums;
  }
  .pictures {
    display: flex;
    flex-wrap: nowrap;
    align-items: flex-start;
    gap: var(--space-4);
    margin-top: var(--space-2);
    overflow-x: auto;
    overscroll-behavior-x: contain;
    scrollbar-width: thin;
    padding-bottom: var(--space-1);
  }
  .pictures a {
    flex: none;
    display: block;
    height: 112px;
    line-height: 0;
    border-radius: var(--r-md);
    overflow: hidden;
    background: var(--well);
    box-shadow: var(--sunk);
  }
  .pictures img {
    display: block;
    width: auto;
    height: 100%;
    max-width: 260px;
    object-fit: contain;
  }
</style>
