<!-- A setting that takes effect the moment it flips. A checkbox with role="switch", so it reads as on and off. -->
<script lang="ts">
  import type { HTMLInputAttributes } from 'svelte/elements';

  let { checked = $bindable(false), ...rest }: HTMLInputAttributes = $props();
</script>

<input {...rest} type="checkbox" role="switch" class="switch" bind:checked />

<style>
  .switch {
    position: relative;
    flex: none;
    width: 32px;
    height: 20px;
    margin: 0;
    background: var(--field);
    border-radius: var(--r-full);
    box-shadow: inset 0 0 0 1px var(--edge);
    cursor: pointer;
    appearance: none;
    transition:
      background-color var(--dur-base) var(--ease-out),
      box-shadow var(--dur-base) ease;
  }
  .switch::before {
    position: absolute;
    top: 3px;
    inset-inline-start: 3px;
    width: 14px;
    height: 14px;
    content: '';
    background: var(--muted);
    border-radius: 50%;
    transition:
      transform var(--dur-base) var(--ease-out),
      background-color var(--dur-base) ease;
  }
  .switch:checked {
    background: var(--accent);
    box-shadow: none;
  }
  .switch:checked::before {
    background: #fff;
    box-shadow: 0 1px 2px rgb(0 0 0 / 0.25);
    transform: translateX(12px);
  }
  .switch:dir(rtl):checked::before {
    transform: translateX(-12px);
  }
  .switch:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  @media (forced-colors: active) {
    .switch {
      forced-color-adjust: none;
      background: Canvas;
      box-shadow: inset 0 0 0 1px CanvasText;
    }
    .switch::before {
      background: CanvasText;
    }
    .switch:checked {
      background: Highlight;
    }
    .switch:checked::before {
      background: HighlightText;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .switch,
    .switch::before {
      transition: none;
    }
  }
</style>
