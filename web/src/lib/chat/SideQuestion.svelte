<script lang="ts">
  import type { SideQuestions } from '../runtime/side-questions.svelte';
  import Markdown from './Markdown.svelte';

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
      <button
        class="close"
        aria-label="dismiss side question"
        onclick={() => void questions.dismiss()}
      >
        ×
      </button>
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
        <button
          class="continue"
          disabled={questions.continuing}
          onclick={() => void questions.continueInNewSession(onopen)}
        >
          {questions.continuing
            ? 'opening…'
            : exchange.continuation_session_id
              ? 'open continued session'
              : 'continue in new session'}
        </button>
      </footer>
    {/if}
  </section>
{/if}

<style>
  .side-question {
    width: 100%;
    margin-bottom: 8px;
    padding: 10px 12px;
    background: var(--well);
    border-radius: 12px;
  }
  header {
    display: flex;
    align-items: center;
    gap: 8px;
  }
  .label {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-strong);
  }
  .status {
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .status.failed {
    color: var(--danger);
  }
  .close {
    margin-left: auto;
    padding: 0 4px;
    color: var(--faint);
    font-size: calc(var(--type-xl) * var(--canvas-scale));
    background: none;
    border: 0;
    cursor: pointer;
  }
  .close:hover {
    color: var(--text);
  }
  .question {
    margin: 6px 0 0;
    font-weight: var(--weight-strong);
    overflow-wrap: anywhere;
  }
  .body {
    margin: 6px 0 0;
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
    margin-top: 8px;
  }
  .continue {
    padding: 5px 11px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: var(--weight-strong);
    background: var(--field);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
  }
  .continue:hover:not(:disabled) {
    background: var(--hover);
  }
  .continue:disabled {
    color: var(--faint);
    cursor: default;
  }
  @media (max-width: 760px) {
    .answer {
      max-height: 36vh;
    }
  }
</style>
