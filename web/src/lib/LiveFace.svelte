<script lang="ts">
  import type { Session } from './api';
  import {
    clock,
    liveFrames,
    liveMood,
    motion,
  } from './transcript/live.svelte';
  import { hasFastAnimation } from './transcript/moods';
  import { prefs } from './ui/prefs.svelte';

  // The face a busy session makes, animated for what it is doing now. Every
  // frame is laid out once in the same cell, so the face holds its width as it
  // moves, and a tick only changes which one has a colour: no layout and no
  // new layers, only a repaint of the face. Changing its text or visibility
  // instead costs the whole page a layout or a relayering twice a second.
  // A screen reader hears an image named for the mood, never the frames.
  let {
    session,
    label = false,
  }: { session: Session | undefined; label?: boolean } = $props();
  const mood = $derived(liveMood(session));
  const set = $derived(
    session ? liveFrames(session.id, mood, session.fast) : [],
  );

  let root = $state<HTMLElement>();
  let visible = $state(true);
  $effect(() => {
    if (!root) return void (visible = true);
    const watcher = new IntersectionObserver(([entry]) => {
      visible = entry.isIntersecting;
    });
    watcher.observe(root);
    return () => watcher.disconnect();
  });

  const animated = $derived(prefs.animateFaces && !motion.reduced);
  const now = $derived(animated ? clock.tick % Math.max(set.length, 1) : 0);

  $effect(() => {
    if (animated && visible) return clock.use();
  });
</script>

{#if session}
  <span class="live" bind:this={root} role="img" aria-label={mood} title={mood}>
    {#if label}<span class="word" aria-hidden="true">{mood}</span>{/if}
    <span
      class="face kaomoji"
      class:speedy={session.fast && hasFastAnimation(mood)}
      aria-hidden="true"
    >
      {#each set as frame, index (index)}<span
          class="frame"
          class:now={index === now}
        >
          {frame}
        </span>{/each}
    </span>
  </span>
{/if}

<style>
  .live {
    display: inline-flex;
    align-items: baseline;
    gap: 6px;
    color: var(--agent);
    white-space: nowrap;
  }
  .word {
    color: var(--muted);
  }
  .face {
    display: inline-grid;
    font-weight: var(--weight-medium);
  }
  .frame {
    grid-area: 1 / 1;
    color: transparent;
    user-select: none;
  }
  .frame.now {
    color: inherit;
    user-select: auto;
  }
  /* Padding reserves terminal cells; right alignment also anchors the runner
     with the proportional fallback fonts used by the browser. */
  .speedy .frame {
    text-align: right;
  }
</style>
