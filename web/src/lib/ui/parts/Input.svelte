<!--
  A one-line text field: 32 high, or 24 with size="sm". Put it in a Field's
  control snippet and pass the snippet's id, describedby and invalid on, so its
  label, help and error are wired. `mono` is for keys, paths and ids.
-->
<script lang="ts">
  import type { HTMLInputAttributes } from 'svelte/elements';

  type Props = Omit<HTMLInputAttributes, 'size'> & {
    value?: HTMLInputAttributes['value'];
    size?: 'sm' | 'md';
    mono?: boolean;
    element?: HTMLInputElement | null;
  };
  let {
    value = $bindable(),
    size = 'md',
    mono = false,
    element = $bindable(),
    class: className = '',
    type = 'text',
    ...rest
  }: Props = $props();
</script>

<input
  {...rest}
  {type}
  class="input {className}"
  data-size={size}
  data-mono={mono || undefined}
  bind:value
  bind:this={element}
/>

<style>
  .input {
    width: 100%;
    min-width: 0;
    height: var(--h-md);
    padding: 0 10px;
    color: var(--text);
    font: inherit;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-md);
    box-shadow: inset 0 0 0 1px var(--edge);
    transition: box-shadow var(--dur-quick) ease;
  }
  .input::placeholder {
    color: var(--muted);
    opacity: 1;
  }
  @media (hover: hover) {
    .input:hover:not(:focus-visible):not([aria-invalid='true']):not(:disabled) {
      box-shadow: inset 0 0 0 1px var(--muted);
    }
  }
  .input:focus-visible {
    box-shadow: inset 0 0 0 1px var(--focus);
    outline-offset: 1px;
  }
  .input[aria-invalid='true'] {
    box-shadow: inset 0 0 0 1px var(--danger);
  }
  .input:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  .input[readonly] {
    background: var(--field);
    box-shadow: inset 0 0 0 1px var(--line);
  }
  .input[data-size='sm'] {
    height: var(--h-sm);
    padding: 0 8px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    border-radius: var(--r-sm);
  }
  .input[data-mono] {
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* Phones zoom into a field whose text is under 16px. */
  @media (max-width: 760px) {
    .input:is([data-size], [data-mono], *) {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale)));
    }
  }
  @media (forced-colors: active) {
    .input {
      border: 1px solid CanvasText;
    }
  }
</style>
