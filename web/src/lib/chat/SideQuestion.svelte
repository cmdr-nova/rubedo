<script lang="ts">
  import type { SideQuestions } from '../runtime/side-questions.svelte';
  import Markdown from './Markdown.svelte';
  import Button from '../ui/parts/Button.svelte';

  let {
    questions,
    onopen,
  }: { questions: SideQuestions; onopen: (sessionId: string) => void } =
    $props();

  const exchange = $derived(questions.exchange);
  const statusText = $derived(
    exchange?.status === 'running' ? 'asking' : exchange?.status,
  );

  function keydown(event: KeyboardEvent) {
    if (event.key !== 'Escape') return;
    event.preventDefault();
    event.stopPropagation();
    void questions.dismiss();
  }
</script>

{#if questions.visible && exchange}
  <!-- svelte-ignore a11y_no_noninteractive_element_interactions (Escape dismisses only while focus is inside the card) -->
  <section class="side-question" aria-label="side question" onkeydown={keydown}>
    <header>
      <span class="label">side question</span>
      <span class="status" class:failed={exchange.status === 'failed'}>
        {statusText}
      </span>
      <Button
        variant="ghost"
        size="sm"
        icon="x"
        label="dismiss side question"
        class="close"
        onclick={() => void questions.dismiss()}
      />
    </header>
    <p class="question">{exchange.question}</p>
    {#if exchange.status === 'running'}
      <p class="body muted" role="status">
        asking the model beside the main task…
      </p>
    {:else if exchange.status === 'answered' && exchange.answer}
      <div class="body answer nowheel holds-wheel">
        <Markdown text={exchange.answer} />
      </div>
    {:else if exchange.status === 'failed'}
      <p class="body error">{exchange.error ?? 'the side question failed'}</p>
    {:else if exchange.status === 'cancelled'}
      <p class="body muted">cancelled</p>
    {/if}
    {#if questions.continueError}
      <p class="body error">{questions.continueError}</p>
    {/if}
    {#if exchange.status === 'answered'}
      <footer>
        <Button
          size="sm"
          busy={questions.continuing}
          disabled={questions.continuing}
          onclick={() => void questions.continueInNewSession(onopen)}
        >
          {exchange.continuation_session_id
            ? 'open continued session'
            : 'continue in new session'}
        </Button>
      </footer>
    {/if}
  </section>
{/if}

<style>
  /* A question asked beside the task, in the tint questions take. */
  .side-question {
    width: 100%;
    margin-bottom: var(--space-4);
    padding: 15px var(--space-6) 14px;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    background: var(--tint);
    border-radius: var(--r-xl);
  }
  header {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .label {
    font-weight: var(--weight-medium);
  }
  .status.failed {
    color: var(--danger);
  }
  header :global(.close) {
    margin-block: -4px;
    margin-inline: auto calc(-1 * var(--inset) - 4.11px);
  }
  .question {
    margin: var(--space-3) 0 0;
    font-size: calc(var(--type-lg) * var(--canvas-scale));
    font-weight: var(--weight-medium);
    overflow-wrap: anywhere;
  }
  .body {
    margin: var(--space-3) 0 0;
    font-size: calc(var(--type-lg) * var(--canvas-scale));
    line-height: 1.5;
    overflow-wrap: anywhere;
  }
  .body.muted {
    color: var(--muted);
  }
  .body.error {
    color: var(--danger);
    white-space: pre-wrap;
  }
  .answer {
    max-height: min(40vh, 320px);
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  footer {
    margin-top: var(--space-5);
  }
  @media (max-width: 760px) {
    .answer {
      max-height: 36vh;
    }
  }
</style>
