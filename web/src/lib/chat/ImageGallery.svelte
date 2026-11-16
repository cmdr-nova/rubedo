<script lang="ts">
  import { onDestroy, tick, type Snippet } from 'svelte';

  let {
    pictures,
    label = 'Image',
    children,
  }: {
    pictures: { src: string }[];
    label?: string;
    children: Snippet<[(event: MouseEvent, index: number) => void]>;
  } = $props();
  let selected = $state<number | null>(null);
  let dialog = $state<HTMLDialogElement>();
  let trigger: HTMLElement | undefined;
  let closeButton = $state<HTMLButtonElement>();
  const picture = $derived(selected === null ? undefined : pictures[selected]);
  let failed = $state(false);

  async function open(event: MouseEvent, index: number) {
    if (
      event.button ||
      event.metaKey ||
      event.ctrlKey ||
      event.shiftKey ||
      event.altKey
    )
      return;
    event.preventDefault();
    event.stopPropagation();
    trigger = event.currentTarget as HTMLElement;
    selected = index;
    failed = false;
    await tick();
    dialog?.showModal();
    closeButton?.focus();
  }
  function close() {
    dialog?.close();
    selected = null;
    trigger?.focus({ preventScroll: true });
    trigger = undefined;
  }
  onDestroy(() => {
    dialog?.close();
    trigger = undefined;
  });
  function move(delta: number) {
    if (selected === null) return;
    selected = (selected + delta + pictures.length) % pictures.length;
    failed = false;
  }
</script>

{@render children(open)}
{#if picture}
  <dialog
    bind:this={dialog}
    {@attach (node) => {
      // Canvas chats have CSS zoom; top-layer dialogs still inherit it.
      document.body.append(node);
      return () => node.remove();
    }}
    class="nowheel holds-wheel"
    aria-label="Image viewer"
    onclose={close}
    oncancel={(event) => {
      event.preventDefault();
      close();
    }}
    onkeydown={(event) => {
      if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
        event.preventDefault();
        move(event.key === 'ArrowLeft' ? -1 : 1);
      }
      event.stopPropagation();
    }}
    onclick={(event) => {
      if (event.target === event.currentTarget) close();
    }}
  >
    <header>
      <span aria-live="polite"
        >{label} {(selected ?? 0) + 1} of {pictures.length}</span
      >
      <a href={picture.src} target="_blank" rel="noopener noreferrer"
        >Open original ↗</a
      >
      <button
        type="button"
        aria-label="Close image viewer"
        onclick={close}
        bind:this={closeButton}>×</button
      >
    </header>
    <div class="image">
      {#key picture.src}
        <img
          src={picture.src}
          alt="{label} {(selected ?? 0) + 1}"
          onerror={() => (failed = true)}
        />
      {/key}
      {#if failed}<p role="status">
          Image unavailable. Try opening the original.
        </p>{/if}
    </div>
    {#if pictures.length > 1}
      <nav aria-label="Image navigation">
        <button
          type="button"
          onclick={() => move(-1)}
          aria-label="Previous image">← Previous</button
        >
        <span class="hint">← → to browse · Esc to close</span>
        <button type="button" onclick={() => move(1)} aria-label="Next image"
          >Next →</button
        >
      </nav>
    {/if}
  </dialog>
{/if}

<style>
  dialog {
    width: min(1200px, calc(100vw - 32px));
    height: min(900px, calc(100dvh - 32px));
    max-width: none;
    max-height: none;
    padding: 0;
    border: 1px solid var(--field);
    border-radius: 12px;
    background: var(--surface);
    color: var(--text);
    overflow: hidden;
  }
  dialog[open] {
    display: flex;
    flex-direction: column;
  }
  dialog::backdrop {
    background: var(--scrim);
    backdrop-filter: blur(6px);
  }
  header,
  nav {
    display: flex;
    align-items: center;
    gap: 16px;
    padding: 12px 16px;
    flex-shrink: 0;
  }
  header > span {
    margin-right: auto;
  }
  header a {
    color: var(--text);
    font-size: 13px;
  }
  button {
    background: var(--well);
    color: var(--text);
    border: 0;
    cursor: pointer;
    min-height: 44px;
    padding: 8px 12px;
    border-radius: 6px;
  }
  header button {
    font-size: 24px;
    width: 44px;
  }
  .image {
    flex: 1;
    min-height: 0;
    position: relative;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 8px 16px;
  }
  img {
    display: block;
    max-width: 100%;
    max-height: 100%;
    object-fit: contain;
  }
  .image p {
    position: absolute;
    padding: 16px;
    background: var(--surface);
  }
  nav {
    justify-content: space-between;
  }
  .hint {
    color: var(--muted);
    font-size: 12px;
  }
  @media (max-width: 600px) {
    dialog {
      width: 100vw;
      height: 100dvh;
      border: 0;
      border-radius: 0;
    }
    header,
    nav {
      gap: 8px;
      padding: 8px 12px;
    }
    header {
      padding-top: max(8px, env(safe-area-inset-top));
    }
    nav {
      padding-bottom: max(8px, env(safe-area-inset-bottom));
    }
    .hint {
      display: none;
    }
    .image {
      padding: 4px 8px;
    }
  }
</style>
