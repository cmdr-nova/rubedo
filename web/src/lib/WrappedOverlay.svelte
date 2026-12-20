<script lang="ts">
  import type { WrappedState } from './api';
  import WrappedView from './views/WrappedView.svelte';

  // A year's wrapped over everything: a tall card in the middle of a dimmed
  // page, or the whole screen of a phone. Esc closes it.
  let {
    year,
    state,
    onclose,
    onstats,
  }: {
    year: number;
    state: WrappedState | null;
    onclose: () => void;
    onstats: () => void;
  } = $props();

  let dialog: HTMLDialogElement;
  $effect(() => {
    const before = document.activeElement;
    dialog.showModal();
    // The story takes the arrows and space from anywhere inside it; its first control takes the focus.
    dialog.querySelector<HTMLElement>('button')?.focus();
    return () => {
      dialog.close();
      if (before instanceof HTMLElement && before.isConnected) before.focus();
    };
  });
</script>

<dialog
  bind:this={dialog}
  class="wrapped-overlay"
  aria-label="albedo wrapped {year}"
  oncancel={(event) => (event.preventDefault(), onclose())}
  onclick={(event) => event.target === dialog && onclose()}
>
  <WrappedView {year} {state} {onclose} {onstats} />
</dialog>

<style>
  .wrapped-overlay {
    width: min(440px, calc(100vw - 32px), calc((100dvh - 48px) * 9 / 16));
    height: min(calc(100dvh - 48px), 820px);
    padding: 0;
    color: var(--text);
    background: var(--surface);
    border: 0;
    border-radius: var(--r-xl);
    box-shadow: var(--overlay);
    overflow: hidden;
    /* The focus is on a control inside, which draws its own ring. */
    outline: none;
    animation: overlay-in var(--dur-slow) var(--ease-out);
  }
  .wrapped-overlay::backdrop {
    background: var(--scrim);
    backdrop-filter: blur(6px);
  }
  @keyframes overlay-in {
    from {
      opacity: 0;
      transform: translateY(8px) scale(0.98);
    }
  }
  @media (max-width: 600px) {
    .wrapped-overlay {
      width: 100vw;
      max-width: none;
      height: 100dvh;
      max-height: none;
      margin: 0;
      border-radius: 0;
      padding: env(safe-area-inset-top) 0 env(safe-area-inset-bottom);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    @keyframes overlay-in {
      from {
        opacity: 0;
      }
    }
  }
</style>
