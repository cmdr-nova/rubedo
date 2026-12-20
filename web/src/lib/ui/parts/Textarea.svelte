<!--
  A field for more than a line. It grows with its text up to 40% of the
  window, then scrolls; it starts three lines high, or one line as tall as an
  Input with `compact`. Wire it from a Field's control snippet like an Input.
  `mono` is for code, json and prompts. ⌘↵ or Ctrl+↵ submits its form, unless
  the consumer's onkeydown handled the key.
-->
<script lang="ts">
  import type { HTMLTextareaAttributes } from 'svelte/elements';

  type Props = HTMLTextareaAttributes & {
    mono?: boolean;
    compact?: boolean;
    element?: HTMLTextAreaElement | null;
  };
  let {
    value = $bindable(),
    mono = false,
    compact = false,
    element = $bindable(),
    class: className = '',
    onkeydown,
    ...rest
  }: Props = $props();

  function keydown(
    event: KeyboardEvent & { currentTarget: HTMLTextAreaElement },
  ) {
    onkeydown?.(event);
    if (event.defaultPrevented || event.isComposing || event.key !== 'Enter')
      return;
    if (!(event.metaKey || event.ctrlKey) || !event.currentTarget.form) return;
    event.preventDefault();
    event.currentTarget.form.requestSubmit();
  }
</script>

<textarea
  {...rest}
  class="textarea {className}"
  data-mono={mono || undefined}
  data-compact={compact || undefined}
  onkeydown={keydown}
  bind:value
  bind:this={element}></textarea>

<style>
  .textarea {
    width: 100%;
    min-width: 0;
    height: auto;
    padding: 8px 10px;
    color: var(--text);
    font: inherit;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-md);
    box-shadow: inset 0 0 0 1px var(--edge);
    transition: box-shadow var(--dur-quick) ease;
    min-height: 76px;
    max-height: 40vh;
    line-height: 1.5;
    resize: vertical;
    field-sizing: content;
  }
  .textarea::placeholder {
    color: var(--muted);
    opacity: 1;
  }
  @media (hover: hover) {
    .textarea:hover:not(:focus-visible):not([aria-invalid='true']):not(
        :disabled
      ) {
      box-shadow: inset 0 0 0 1px var(--muted);
    }
  }
  .textarea:focus-visible {
    box-shadow: inset 0 0 0 1px var(--focus);
    outline-offset: 1px;
  }
  .textarea[aria-invalid='true'] {
    box-shadow: inset 0 0 0 1px var(--danger);
  }
  .textarea:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  .textarea[readonly] {
    background: var(--field);
    box-shadow: inset 0 0 0 1px var(--line);
  }
  /* One line as tall as an Input, growing with its text. */
  .textarea[data-compact] {
    min-height: var(--h-md);
    padding-block: calc((var(--h-md) - 1.5em) / 2);
    resize: none;
  }
  .textarea[data-mono] {
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* Phones zoom into a field whose text is under 16px. */
  @media (max-width: 760px) {
    .textarea:is([data-size], [data-mono], *) {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale)));
    }
  }
  @media (forced-colors: active) {
    .textarea {
      border: 1px solid CanvasText;
    }
  }
</style>
