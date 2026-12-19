<!--
  The one button. Four intents: primary (the one thing to do here), default
  (raised), ghost (quiet) and danger. Three sizes: sm 24, md 32, lg 40, each a
  step taller on a coarse pointer. An icon-only button needs `label`, which is
  its accessible name. `pressed` makes it a toggle; `busy` keeps its width and
  shows a spinner. With `href` it is a link that looks like a button.
-->
<script lang="ts">
  import type { Snippet } from 'svelte';
  import type {
    HTMLAnchorAttributes,
    HTMLButtonAttributes,
  } from 'svelte/elements';
  import Icon from '../foundation/Icon.svelte';
  import type { IconName } from '../foundation/icons';

  type Props = HTMLButtonAttributes &
    Pick<HTMLAnchorAttributes, 'target' | 'rel' | 'download'> & {
      variant?: 'default' | 'primary' | 'ghost' | 'danger';
      size?: 'sm' | 'md' | 'lg';
      icon?: IconName;
      /** The accessible name of an icon-only button. */
      label?: string;
      pressed?: boolean;
      busy?: boolean;
      /** A filled danger button, for the confirming step of something destructive. */
      solid?: boolean;
      href?: string;
      children?: Snippet;
    };
  let {
    variant = 'default',
    size = 'md',
    icon,
    label,
    pressed,
    busy = false,
    solid = false,
    href,
    children,
    class: className = '',
    type = 'button',
    ...rest
  }: Props = $props();
  const iconOnly = $derived(!children);
</script>

{#if href}
  <a
    class="btn {className}"
    data-variant={variant}
    data-size={size}
    data-icon={iconOnly || undefined}
    {...rest as HTMLAnchorAttributes}
    aria-label={label ?? rest['aria-label']}
    {href}
  >
    {#if icon}<Icon name={icon} />{/if}
    {@render children?.()}
  </a>
{:else}
  <button
    {...rest}
    {type}
    class="btn {className}"
    data-variant={variant}
    data-size={size}
    data-icon={iconOnly || undefined}
    data-solid={solid || undefined}
    aria-label={label ?? rest['aria-label']}
    aria-pressed={pressed}
    aria-busy={busy || undefined}
  >
    {#if busy}<span class="spinner" aria-hidden="true"></span>{/if}
    {#if icon}<Icon name={icon} />{/if}
    {@render children?.()}
  </button>
{/if}

<style>
  .btn {
    --h: var(--h-md);
    --px: 12px;
    --r: var(--r-md);
    --inset: var(--px);
    position: relative;
    display: inline-flex;
    flex: none;
    align-items: center;
    justify-content: center;
    gap: var(--space-3);
    height: var(--h);
    min-width: var(--h);
    padding: 0 var(--px);
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-decoration: none;
    background: var(--raised);
    border: 0;
    border-radius: var(--r);
    box-shadow: var(--rise);
    cursor: pointer;
    transition:
      transform var(--dur-quick) var(--ease-out),
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
    -webkit-tap-highlight-color: transparent;
    user-select: none;
  }
  .btn:active:not(:disabled) {
    transform: var(--press);
  }
  @media (hover: hover) {
    .btn:hover:not(:disabled) {
      background: color-mix(in oklab, var(--raised), var(--text) 4%);
    }
  }
  .btn[data-size='sm'] {
    --h: var(--h-sm);
    --px: 8px;
    --r: var(--r-sm);
    gap: var(--space-2);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .btn[data-size='sm'] :global(.icon) {
    --icon: 14px;
  }
  .btn[data-size='lg'] {
    --h: var(--h-lg);
    --px: 16px;
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  .btn[data-icon] {
    width: var(--h);
    padding: 0;
    --inset: calc((var(--h) - var(--icon)) / 2);
  }
  .btn[data-variant='primary'] {
    color: var(--on-accent);
    background: var(--accent);
    box-shadow: 0 1px 2px color-mix(in oklab, var(--accent) 30%, transparent);
  }
  @media (hover: hover) {
    .btn[data-variant='primary']:hover:not(:disabled) {
      background: color-mix(in oklab, var(--accent), var(--on-accent) 10%);
    }
  }
  .btn[data-variant='ghost'] {
    color: var(--muted);
    background: transparent;
    box-shadow: none;
  }
  @media (hover: hover) {
    .btn[data-variant='ghost']:hover:not(:disabled) {
      color: var(--text);
      background: var(--hover);
    }
  }
  .btn[data-variant='ghost']:is([aria-pressed='true'], [aria-expanded='true']) {
    color: var(--text);
    background: var(--pressed);
  }
  .btn[data-variant='default'][aria-pressed='true'] {
    color: var(--accent);
    background: var(--accent-soft);
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--accent) 30%, transparent);
  }
  .btn[data-variant='danger'] {
    color: var(--danger);
  }
  .btn[data-variant='danger'][data-solid] {
    color: #fff;
    background: color-mix(in oklab, var(--danger), #000 8%);
    box-shadow: 0 1px 2px color-mix(in oklab, var(--danger) 30%, transparent);
  }
  :global(:root[data-theme='dark']) .btn[data-variant='danger'][data-solid] {
    color: #000;
    background: var(--danger);
  }
  .btn:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  .btn[aria-busy='true'] {
    color: transparent;
    cursor: progress;
  }
  .btn[aria-busy='true'] > :global(:not(.spinner)) {
    visibility: hidden;
  }
  .spinner {
    position: absolute;
    width: 14px;
    height: 14px;
    color: var(--text);
    border: 1.75px solid color-mix(in oklab, currentColor 22%, transparent);
    border-top-color: currentColor;
    border-radius: 50%;
    animation: spin 0.7s linear infinite;
  }
  .btn[data-variant='primary'] .spinner {
    color: var(--on-accent);
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  .btn :global(kbd) {
    margin-inline-end: calc((var(--h) - var(--h-xs)) / 2 - var(--px));
  }
  @media (prefers-reduced-motion: reduce) {
    .btn {
      transition: none;
    }
    .btn:active:not(:disabled) {
      transform: none;
    }
    .spinner {
      animation-duration: 2.4s;
    }
  }
  .btn[data-variant='primary'] :global(kbd) {
    color: var(--on-accent);
    background: rgb(255 255 255 / 0.18);
    box-shadow: none;
  }
</style>
