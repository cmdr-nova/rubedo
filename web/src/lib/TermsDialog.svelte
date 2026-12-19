<script lang="ts">
  import type { LoginTerms } from './api';
  import Icon from './ui/foundation/Icon.svelte';
  import Button from './ui/parts/Button.svelte';
  import Dialog from './ui/parts/Dialog.svelte';

  // A provider's warning that its sign-in breaks its terms outside its own
  // apps, centred over the page like the terminal's box: Enter or the primary
  // button goes on, Esc or the other button backs out. The focus goes back to
  // the message's field when it goes away.
  let {
    terms,
    title,
    back,
    proceed,
    once = false,
    onback,
    onproceed,
  }: {
    terms: LoginTerms;
    title: string;
    back: string;
    proceed: string;
    /** Says the warning will not come back after `proceed`. */
    once?: boolean;
    onback: () => void;
    onproceed: () => void;
  } = $props();

  // Enter on a focused button is that button's; anywhere else it goes on.
  function keydown(event: KeyboardEvent) {
    const target = event.target as HTMLElement;
    if (
      event.key === 'Enter' &&
      !event.isComposing &&
      !target.closest('button')
    )
      onproceed();
    else if (event.key === 'Escape') onback();
    else return;
    event.preventDefault();
    event.stopPropagation();
  }
</script>

<Dialog
  role="alertdialog"
  aria-labelledby="terms-headline"
  width="480px"
  focus=".proceed"
  sheet
  oncancel={onback}
  onkeydown={keydown}
>
  {#snippet header()}
    <p class="source">
      <span class="title">{title}</span><span class="about">{terms.about}</span>
    </p>
    <h2 id="terms-headline">
      <Icon name="triangle-alert" />{terms.headline}
    </h2>
  {/snippet}
  {#each terms.paragraphs as paragraph, index (index)}
    <p>{paragraph}</p>
  {/each}
  {#if once}<p class="once">albedo shows this once per provider.</p>{/if}
  {#snippet footer()}
    <Button onclick={onback}>{back}<kbd>esc</kbd></Button>
    <Button variant="primary" class="proceed" onclick={onproceed}>
      {proceed}<kbd>↵</kbd>
    </Button>
  {/snippet}
</Dialog>

<style>
  p {
    margin: 0;
    color: var(--muted);
    line-height: 1.5;
    text-wrap: pretty;
  }
  .source {
    display: flex;
    align-items: baseline;
    gap: var(--space-4);
    min-width: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .title {
    flex: none;
    color: var(--text);
    font-family: var(--mono);
    font-weight: var(--weight-medium);
  }
  .about {
    min-width: 0;
    overflow: hidden;
    font-family: var(--mono);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  h2 {
    line-height: 1.35;
  }
  h2 :global(.icon) {
    color: var(--danger);
  }
  .once {
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
</style>
