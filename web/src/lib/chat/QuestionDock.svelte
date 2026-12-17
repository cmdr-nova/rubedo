<script lang="ts">
  import type { SessionQuestions } from '../runtime/questions.svelte';

  let { questions }: { questions: SessionQuestions } = $props();

  const set = $derived(questions.activeSet);
  const total = $derived(set?.questions.length ?? 0);
  const idx = $derived(
    total > 0 ? Math.min(Math.max(0, questions.activeIdx), total - 1) : 0,
  );
  const current = $derived(set?.questions[idx] ?? null);
  const dr = $derived(
    set && current
      ? questions.draft(set.id, current.id)
      : { selected: [], custom: '', useCustom: false },
  );
  const customChosen = $derived(
    current
      ? current.multi
        ? dr.custom.trim().length > 0
        : dr.useCustom
      : false,
  );
  const done = $derived(set ? questions.answeredCount(set) : 0);
  const heading = $derived(
    set?.title || (total === 1 ? 'Question' : `${total} questions`),
  );
  const isLast = $derived(idx >= total - 1);

  function keydown(event: KeyboardEvent) {
    if (!set || !current) return;
    if ((event.metaKey || event.ctrlKey) && event.key === 'Enter') {
      event.preventDefault();
      event.stopPropagation();
      void questions.submit(set);
      return;
    }
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      questions.collapsed = true;
      return;
    }
    const tag = (event.target as HTMLElement | null)?.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA') return;
    if (/^[1-9]$/.test(event.key) && current.options.length > 0) {
      const pick = Number(event.key) - 1;
      if (pick < current.options.length) {
        event.preventDefault();
        questions.pickOption(set.id, current, pick);
      } else if (pick === current.options.length) {
        event.preventDefault();
        questions.activateCustom(set.id, current);
        const input = (event.currentTarget as HTMLElement).querySelector(
          `input[data-custom="${current.id}"]`,
        ) as HTMLInputElement | null;
        input?.focus();
      }
    }
  }
</script>

{#if set && current}
  {#if questions.collapsed}
    <button
      type="button"
      class="q-collapsed"
      class:blocking={set.blocking}
      aria-expanded="false"
      onclick={() => (questions.collapsed = false)}
    >
      <span class="q-mark" aria-hidden="true">?</span>
      <span class="q-collapsed-title">{heading}</span>
      <span class="q-collapsed-meta">{done}/{total}</span>
      {#if questions.sets.length > 1}
        <span class="q-collapsed-meta">+{questions.sets.length - 1}</span>
      {/if}
      {#if set.blocking}
        <span class="q-mode">waiting</span>
      {/if}
      <span class="q-collapsed-cta" aria-hidden="true">▴</span>
    </button>
  {:else}
    <!-- svelte-ignore a11y_no_noninteractive_element_interactions (keyboard shortcuts scoped to the question dock) -->
    <section
      class="q-card"
      class:blocking={set.blocking}
      aria-label={heading}
      onkeydown={keydown}
    >
      <header class="q-head">
        <span class="q-mark" aria-hidden="true">?</span>
        <span class="q-title">{heading}</span>
        {#if questions.sets.length > 1}
          <div class="set-switch" role="group" aria-label="open question sets">
            {#each questions.sets as item, sIdx (item.id)}
              <button
                type="button"
                class="set-pill"
                class:active={item.id === set.id}
                onclick={() => questions.selectSet(item.id)}
              >
                {sIdx + 1}
              </button>
            {/each}
          </div>
        {/if}
        <span class="spacer"></span>
        {#if set.blocking}
          <span class="q-mode">waiting</span>
        {/if}
        <button
          type="button"
          class="icon-btn"
          aria-label="collapse questions"
          aria-expanded="true"
          title="Collapse (Esc)"
          onclick={() => (questions.collapsed = true)}
        >
          ▾
        </button>
      </header>

      {#if total > 1}
        <div class="q-tabs" role="tablist" aria-label="questions">
          {#each set.questions as item, qIdx (item.id)}
            <button
              type="button"
              role="tab"
              aria-selected={qIdx === idx}
              class="q-tab"
              class:active={qIdx === idx}
              onclick={() => (questions.activeIdx = qIdx)}
            >
              <span
                class="state-dot"
                class:answered={questions.isAnswered(set.id, item)}
              ></span>
              {item.label}
            </button>
          {/each}
        </div>
      {/if}

      <div class="q-body nowheel holds-wheel">
        <p class="q-prompt">{current.question}</p>
        {#if current.options.length === 0}
          <textarea
            class="free-textarea"
            rows="2"
            placeholder={current.placeholder || 'Your answer…'}
            value={dr.custom}
            disabled={questions.submitting}
            oninput={(e) =>
              questions.setCustom(
                set.id,
                current,
                (e.currentTarget as HTMLTextAreaElement).value,
              )}></textarea>
        {:else}
          <div class="opt-list">
            {#each current.options as opt, oIdx (oIdx)}
              {@const chosen =
                dr.selected.includes(oIdx) && (current.multi || !dr.useCustom)}
              {@const isRec = current.recommended.includes(oIdx)}
              <button
                type="button"
                class="opt-row"
                class:chosen
                disabled={questions.submitting}
                onclick={() => questions.pickOption(set.id, current, oIdx)}
              >
                <span class="opt-ctrl" class:multi={current.multi}>
                  {#if chosen}{current.multi ? '✓' : '●'}{/if}
                </span>
                <span class="opt-main">
                  <span class="opt-top">
                    <span class="opt-label">{opt.label}</span>
                    {#if isRec}
                      <span class="rec-pill">recommended</span>
                    {/if}
                  </span>
                  {#if opt.description}
                    <span class="opt-desc">{opt.description}</span>
                  {/if}
                </span>
              </button>
            {/each}

            <div class="custom-row" class:chosen={customChosen}>
              <span class="opt-ctrl" class:multi={current.multi}>
                {#if customChosen}{current.multi ? '+' : '●'}{/if}
              </span>
              <input
                type="text"
                data-custom={current.id}
                value={dr.custom}
                disabled={questions.submitting}
                placeholder={current.placeholder || 'Something else…'}
                onfocus={() => questions.activateCustom(set.id, current)}
                oninput={(e) =>
                  questions.setCustom(
                    set.id,
                    current,
                    (e.currentTarget as HTMLInputElement).value,
                  )}
              />
            </div>
          </div>
        {/if}

        {#if questions.error}
          <p class="q-error" role="alert">{questions.error}</p>
        {/if}
      </div>

      <footer class="q-foot">
        {#if questions.isAnswered(set.id, current)}
          <button
            type="button"
            class="btn subtle"
            disabled={questions.submitting}
            onclick={() => questions.clearQuestion(set.id, current.id)}
          >
            clear
          </button>
        {/if}
        <button
          type="button"
          class="btn subtle"
          disabled={questions.submitting}
          onclick={() => void questions.dismiss(set)}
        >
          dismiss
        </button>
        <span class="spacer"></span>
        {#if !isLast}
          <button
            type="button"
            class="btn"
            disabled={questions.submitting}
            onclick={() => (questions.activeIdx = idx + 1)}
          >
            {questions.isAnswered(set.id, current) ? 'next →' : 'skip →'}
          </button>
        {/if}
        <button
          type="button"
          class="btn primary"
          disabled={questions.submitting}
          onclick={() => void questions.submit(set)}
        >
          {questions.submitting ? 'sending…' : 'send'}
          <span class="kbd" aria-hidden="true">⌘↵</span>
        </button>
      </footer>
    </section>
  {/if}
{/if}

<style>
  .q-collapsed {
    width: 100%;
    margin-bottom: 8px;
    padding: 8px 12px;
    display: flex;
    align-items: center;
    gap: 8px;
    text-align: left;
    background: var(--well);
    border: 1px solid color-mix(in oklab, var(--text) 12%, transparent);
    border-radius: 11px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    cursor: pointer;
  }
  .q-collapsed:hover {
    background: var(--field);
  }
  .q-collapsed.blocking {
    border-color: color-mix(in oklab, var(--accent) 34%, transparent);
  }
  .q-collapsed-title {
    font-weight: var(--weight-strong);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .q-collapsed-meta {
    color: var(--faint);
    white-space: nowrap;
  }
  .q-collapsed-cta {
    margin-left: auto;
    color: var(--faint);
  }
  .q-collapsed .q-mode + .q-collapsed-cta {
    margin-left: 0;
  }

  .q-card {
    width: 100%;
    margin-bottom: 8px;
    background: var(--well);
    border: 1px solid color-mix(in oklab, var(--text) 12%, transparent);
    border-radius: 12px;
    overflow: hidden;
    display: flex;
    flex-direction: column;
  }
  .q-card.blocking {
    border-color: color-mix(in oklab, var(--accent) 34%, transparent);
  }

  .q-head {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 9px 12px 7px;
    border-bottom: 1px solid color-mix(in oklab, var(--text) 8%, transparent);
  }
  .q-mark {
    width: 20px;
    height: 20px;
    border-radius: 6px;
    background: color-mix(in oklab, var(--accent) 14%, transparent);
    color: var(--accent);
    display: grid;
    place-items: center;
    font-weight: 700;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    flex-shrink: 0;
  }
  .q-title {
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-strong);
    color: var(--text);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
    min-width: 0;
  }
  .set-switch {
    display: inline-flex;
    gap: 3px;
  }
  .set-pill {
    border: 1px solid color-mix(in oklab, var(--text) 14%, transparent);
    background: transparent;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    padding: 1px 6px;
    border-radius: 999px;
    cursor: pointer;
  }
  .set-pill.active {
    background: var(--surface);
    color: var(--text);
    border-color: color-mix(in oklab, var(--accent) 45%, transparent);
  }
  .q-mode {
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    font-weight: var(--weight-strong);
    padding: 2px 8px;
    border-radius: 999px;
    white-space: nowrap;
    flex-shrink: 0;
    background: color-mix(in oklab, var(--accent) 13%, transparent);
    color: var(--accent);
  }
  .q-collapsed .q-mode {
    margin-left: auto;
  }
  .icon-btn {
    border: 0;
    background: transparent;
    color: var(--faint);
    cursor: pointer;
    width: 24px;
    height: 24px;
    border-radius: 6px;
    display: grid;
    place-items: center;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .icon-btn:hover {
    background: var(--hover);
    color: var(--text);
  }

  .q-tabs {
    display: flex;
    align-items: center;
    gap: 4px;
    padding: 6px 12px 3px;
    overflow-x: auto;
    scrollbar-width: none;
  }
  .q-tabs::-webkit-scrollbar {
    display: none;
  }
  .q-tab {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    border: 1px solid transparent;
    background: transparent;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    font-weight: 550;
    padding: 4px 9px;
    border-radius: 8px;
    cursor: pointer;
    white-space: nowrap;
  }
  .q-tab:hover {
    background: var(--hover);
    color: var(--text);
  }
  .q-tab.active {
    background: var(--surface);
    color: var(--text);
    border-color: color-mix(in oklab, var(--text) 12%, transparent);
  }
  .state-dot {
    width: 6px;
    height: 6px;
    border-radius: 50%;
    border: 1.5px solid var(--faint);
  }
  .state-dot.answered {
    background: var(--added);
    border-color: var(--added);
  }

  .q-body {
    padding: 8px 12px 10px;
    display: flex;
    flex-direction: column;
    gap: 7px;
    max-height: 280px;
    overflow-y: auto;
  }
  .q-prompt {
    margin: 0;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: 550;
    color: var(--text);
  }

  .opt-list {
    display: flex;
    flex-direction: column;
    gap: 5px;
  }
  .opt-row {
    display: flex;
    align-items: flex-start;
    gap: 9px;
    width: 100%;
    text-align: left;
    padding: 8px 10px;
    border-radius: 9px;
    border: 1px solid color-mix(in oklab, var(--text) 11%, transparent);
    background: var(--surface);
    color: var(--text);
    font: inherit;
    cursor: pointer;
  }
  .opt-row:hover {
    border-color: color-mix(in oklab, var(--accent) 36%, transparent);
  }
  .opt-row.chosen {
    background: color-mix(in oklab, var(--accent) 9%, var(--surface));
    border-color: color-mix(in oklab, var(--accent) 52%, transparent);
  }
  .opt-ctrl {
    width: 16px;
    height: 16px;
    margin-top: 2px;
    border-radius: 50%;
    border: 1.5px solid var(--faint);
    display: grid;
    place-items: center;
    flex-shrink: 0;
    font-size: 10px;
    color: var(--surface);
  }
  .opt-ctrl.multi {
    border-radius: 4px;
  }
  .opt-row.chosen .opt-ctrl,
  .custom-row.chosen .opt-ctrl {
    border-color: var(--accent);
    background: var(--accent);
  }
  .opt-main {
    flex: 1;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: 1px;
  }
  .opt-top {
    display: flex;
    align-items: center;
    gap: 6px;
    flex-wrap: wrap;
  }
  .opt-label {
    font-weight: var(--weight-strong);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .rec-pill {
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    font-weight: var(--weight-strong);
    padding: 1px 6px;
    border-radius: 999px;
    background: color-mix(in oklab, var(--accent) 13%, transparent);
    color: var(--accent);
  }
  .opt-desc {
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    color: var(--muted);
  }

  .custom-row {
    display: flex;
    align-items: center;
    gap: 9px;
    padding: 7px 10px;
    border-radius: 9px;
    border: 1px solid color-mix(in oklab, var(--text) 11%, transparent);
    background: var(--surface);
  }
  .custom-row.chosen {
    background: color-mix(in oklab, var(--accent) 9%, var(--surface));
    border-color: color-mix(in oklab, var(--accent) 52%, transparent);
  }
  .custom-row input,
  .free-textarea {
    flex: 1;
    border: 0;
    outline: none;
    background: transparent;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .custom-row input::placeholder,
  .free-textarea::placeholder {
    color: var(--faint);
  }
  .free-textarea {
    width: 100%;
    min-height: 58px;
    resize: vertical;
    padding: 8px 10px;
    border-radius: 9px;
    border: 1px solid color-mix(in oklab, var(--text) 12%, transparent);
    background: var(--surface);
  }
  .free-textarea:focus {
    border-color: var(--accent);
    box-shadow: 0 0 0 2px var(--focus-ring);
  }
  .q-error {
    margin: 0;
    color: var(--danger);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
  }

  .q-foot {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 8px 12px;
    border-top: 1px solid color-mix(in oklab, var(--text) 8%, transparent);
    background: color-mix(in oklab, var(--well), var(--surface) 25%);
    flex-wrap: wrap;
  }
  .spacer {
    flex: 1;
  }
  .btn {
    border: 1px solid color-mix(in oklab, var(--text) 14%, transparent);
    background: var(--surface);
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    font-weight: 550;
    padding: 5px 10px;
    border-radius: 8px;
    cursor: pointer;
    display: inline-flex;
    align-items: center;
    gap: 5px;
  }
  .btn:hover:not(:disabled) {
    background: var(--hover);
  }
  .btn:disabled {
    opacity: 0.55;
    cursor: default;
  }
  .btn.subtle {
    border-color: transparent;
    background: transparent;
    color: var(--muted);
    padding: 5px 7px;
  }
  .btn.subtle:hover:not(:disabled) {
    color: var(--text);
    background: var(--hover);
  }
  .btn.primary {
    background: var(--accent);
    border-color: var(--accent);
    color: var(--surface);
    font-weight: var(--weight-strong);
  }
  .btn.primary:hover:not(:disabled) {
    filter: brightness(1.06);
  }
  .kbd {
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    opacity: 0.78;
  }

  @media (max-width: 760px) {
    .opt-row,
    .custom-row {
      min-height: 44px;
    }
    .kbd {
      display: none;
    }
    .q-tab {
      min-height: 34px;
    }
  }
</style>
