<!--
  News that does not need you: one line at the bottom end of the window, an
  optional action and a close button. It stays while pointed at or focused,
  and goes after `seconds` otherwise (0 keeps it until closed). A status
  region, so a screen reader hears it without losing its place.
-->
<script lang="ts">
  import Icon from '../foundation/Icon.svelte';
  import type { IconName } from '../foundation/icons';
  import Button from './Button.svelte';

  let {
    title,
    desc,
    icon,
    tone,
    action,
    seconds = 0,
    ondismiss,
  }: {
    title: string;
    desc?: string;
    icon?: IconName;
    tone?: 'success' | 'danger';
    /** The one thing to do about it; the toast goes once it runs. */
    action?: { label: string; run: () => void };
    seconds?: number;
    ondismiss: () => void;
  } = $props();

  let held = $state(false);

  $effect(() => {
    if (!seconds || held) return;
    const timer = setTimeout(ondismiss, seconds * 1000);
    return () => clearTimeout(timer);
  });
</script>

<div
  class="toast"
  data-tone={tone}
  role={tone === 'danger' ? 'alert' : 'status'}
  onpointerenter={() => (held = true)}
  onpointerleave={() => (held = false)}
  onfocusin={() => (held = true)}
  onfocusout={() => (held = false)}
>
  {#if icon}<Icon name={icon} />{/if}
  <div class="body">
    <p class="title">{title}</p>
    {#if desc}<p class="desc">{desc}</p>{/if}
  </div>
  {#if action}
    <Button
      size="sm"
      variant="primary"
      onclick={() => {
        action.run();
        ondismiss();
      }}
    >
      {action.label}
    </Button>
  {/if}
  <Button
    variant="ghost"
    size="sm"
    icon="x"
    label="dismiss"
    onclick={ondismiss}
  />
</div>

<style>
  .toast {
    position: fixed;
    inset: auto max(16px, env(safe-area-inset-right))
      max(16px, env(safe-area-inset-bottom)) auto;
    z-index: var(--z-toast);
    display: flex;
    gap: var(--space-5);
    align-items: center;
    width: 360px;
    max-width: calc(100vw - 32px);
    padding: var(--space-5) var(--space-4) var(--space-5) var(--space-6);
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
    animation: toast-in var(--dur-slow) var(--ease-out);
  }
  @keyframes toast-in {
    from {
      opacity: 0;
      transform: translateY(12px);
    }
  }
  .toast > :global(.icon) {
    flex: none;
    color: var(--accent);
  }
  .toast[data-tone='success'] > :global(.icon) {
    color: var(--success);
  }
  .toast[data-tone='danger'] > :global(.icon) {
    color: var(--danger);
  }
  .body {
    flex: 1;
    min-width: 0;
  }
  p {
    margin: 0;
  }
  .title {
    font-weight: var(--weight-medium);
  }
  .desc {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  @media (max-width: 600px) {
    .toast {
      inset-inline: 8px;
      bottom: max(8px, env(safe-area-inset-bottom));
      width: auto;
      max-width: none;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    @keyframes toast-in {
      from {
        opacity: 0;
      }
    }
  }
</style>
