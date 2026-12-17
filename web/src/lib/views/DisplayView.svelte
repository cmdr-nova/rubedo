<script lang="ts">
  import { File, type SelectedLineRange } from '@pierre/diffs';
  import { untrack } from 'svelte';
  import { diffKey, diffs } from '../sessions/anchors';
  import { copyText, readContentBatch } from '../api';
  import { oneLine, type Trace } from '../transcript/burst';
  import Markdown from '../chat/Markdown.svelte';
  import { parseDisplay, type DisplayMode } from '../transcript/display';
  import { prefs } from '../ui/prefs.svelte';
  import DiffView from './DiffView.svelte';

  // Generic display viewer: shows one `display()` activity from a cell's trace
  // as rendered Markdown, syntax-highlighted code, or a unified diff. On the
  // canvas its controls sit in `WindowFrame`'s title bar (`toolbar = false`);
  // in the phone dock or zen desk (`toolbar = true`) it draws a compact bar.
  let {
    sessionId,
    entryId,
    index = 0,
    title = '',
    detail: initialDetail,
    description = '',
    windowId = `display:${sessionId}:${entryId}:${index}`,
    chosen = $bindable<'rendered' | 'raw' | null>(null),
    toolbar = false,
    ontitle,
    onstate,
    oncomment,
  }: {
    sessionId: string;
    entryId: string;
    index?: number;
    title?: string;
    detail?: string;
    description?: string;
    windowId?: string;
    chosen?: 'rendered' | 'raw' | null;
    toolbar?: boolean;
    ontitle?: (title: string) => void;
    onstate?: (state: {
      natural: DisplayMode;
      mode: DisplayMode;
      text: string;
    }) => void;
    oncomment?: (
      path: string,
      change: number,
      range: SelectedLineRange,
    ) => void;
  } = $props();

  let loadedTitle = $state('');
  let loadedDetail = $state<string | null>(null);
  let loading = $state(false);
  let problem = $state('');
  let copied = $state(false);
  let container = $state<HTMLElement>();
  let view = $state.raw<File>();

  const target = $derived(title || loadedTitle || 'display');
  const detail = $derived(
    initialDetail !== undefined ? initialDetail : (loadedDetail ?? ''),
  );
  const parsed = $derived(parseDisplay(target, detail, description));
  const mode = $derived<DisplayMode>(
    chosen === 'raw'
      ? 'code'
      : chosen === 'rendered'
        ? parsed.natural === 'code'
          ? 'markdown'
          : parsed.natural
        : parsed.natural,
  );
  const rawText = $derived(parsed.body);

  $effect(() => {
    const natural = parsed.natural;
    const current = mode;
    const text = rawText || detail;
    untrack(() => onstate?.({ natural, mode: current, text }));
  });

  $effect(() => {
    const sid = sessionId;
    const eid = entryId;
    const at = index;
    const given = initialDetail;
    if (given !== undefined) {
      loadedDetail = null;
      problem = '';
      loading = false;
      return;
    }
    const abort = new AbortController();
    loading = true;
    problem = '';
    loadedDetail = null;
    readContentBatch(sid, [`${eid}:trace`], abort.signal)
      .then((fields) => {
        if (abort.signal.aborted) return;
        const raw = fields.get(eid)?.trace;
        if (!raw) {
          problem = 'this display entry is no longer in the transcript';
          return;
        }
        const trace = JSON.parse(raw) as Trace;
        const displays = (trace.activities ?? []).filter(
          (activity) => activity.kind === 'display',
        );
        const found = displays[at];
        if (!found) {
          problem = 'this display block was not found in the trace';
          return;
        }
        loadedTitle = oneLine(found.target) || 'display';
        loadedDetail = found.detail ?? '';
        if (!title) untrack(() => ontitle?.(loadedTitle));
      })
      .catch((failure) => {
        if (!abort.signal.aborted)
          problem = String((failure as Error)?.message ?? failure);
      })
      .finally(() => {
        if (!abort.signal.aborted) loading = false;
      });
    return () => abort.abort();
  });

  // Register code mode as a context-only diff so line notes on the canvas can quote lines.
  $effect(() => {
    if (mode !== 'code' || !rawText) return;
    const lines = rawText.replace(/\n$/, '').split('\n');
    const path = parsed.fileName;
    const codeKey = diffKey(windowId, path, -1);
    diffs.set(codeKey, {
      path,
      change: -1,
      diff: `--- a/${path}\n+++ b/${path}\n@@ -1,${lines.length} +1,${lines.length} @@\n${lines.map((line) => ` ${line}`).join('\n')}`,
    });
    return () => diffs.delete(codeKey);
  });

  $effect(() => {
    if (!container || mode !== 'code' || !rawText) return;
    const wrap = prefs.wrapCode;
    const path = parsed.fileName;
    const shown = new File({
      theme: { dark: 'pierre-dark', light: 'pierre-light' },
      themeType: untrack(() => prefs.resolved),
      overflow: wrap ? 'wrap' : 'scroll',
      disableFileHeader: true,
      enableGutterUtility: !!oncomment,
      onGutterUtilityClick: (range) => {
        oncomment?.(path, -1, range);
        setTimeout(() => shown.setSelectedLines(null));
      },
      unsafeCSS: `:host {
        --diffs-light-bg: var(--well) !important;
        --diffs-dark-bg: var(--well) !important;
        --diffs-selection-color-override: var(--accent);
        --diffs-font-family: var(--mono);
        --diffs-font-size: calc(12px * var(--canvas-scale));
        --diffs-line-height: 19px;
      }`,
    });
    shown.render({
      file: {
        name: path.split('/').pop() ?? path,
        contents: rawText.replace(/\n$/, ''),
      },
      containerWrapper: container,
    });
    view = shown;
    return () => {
      shown.cleanUp();
      view = undefined;
    };
  });

  $effect(() => {
    view?.setThemeType(prefs.resolved);
  });

  async function copy() {
    await copyText(rawText || detail);
    copied = true;
    setTimeout(() => (copied = false), 1400);
  }
</script>

<div class="display-view">
  {#if toolbar}
    <div class="toolbar">
      <div class="seg" role="tablist" aria-label="display format">
        <button
          role="tab"
          aria-selected={mode !== 'code'}
          class:on={mode !== 'code'}
          onclick={() => (chosen = 'rendered')}
        >
          {parsed.natural === 'diff' ? 'diff' : 'rendered'}
        </button>
        <button
          role="tab"
          aria-selected={mode === 'code'}
          class:on={mode === 'code'}
          onclick={() => (chosen = 'raw')}
        >
          {parsed.natural === 'code' ? 'code' : 'raw'}
        </button>
      </div>
      <span class="grow"></span>
      {#if mode === 'code' || mode === 'diff'}
        <button
          class="tool-btn"
          aria-pressed={prefs.wrapCode}
          title="wrap long lines"
          onclick={() => (prefs.wrapCode = !prefs.wrapCode)}
        >
          wrap
        </button>
      {/if}
      <button
        class="tool-btn"
        onclick={copy}
        title={copied ? 'copied' : 'copy content'}
      >
        {copied ? 'copied' : 'copy'}
      </button>
    </div>
  {/if}

  <div class="stream nowheel">
    {#if problem}
      <p class="quiet">
        <span aria-hidden="true">(｡•︿•｡)</span> couldn't load display: {problem}
      </p>
    {:else if loading}
      <p class="quiet">
        <span aria-hidden="true">(・ω・)ﾉ</span> loading display…
      </p>
    {:else if !detail}
      <p class="quiet">nothing displayed</p>
    {:else if mode === 'diff'}
      {#if parsed.header}
        <div class="header"><Markdown text={parsed.header} /></div>
      {/if}
      {#each parsed.files as file, partIndex (`${file.path}:${partIndex}`)}
        <section class="diff-card">
          {#if parsed.files.length > 1}
            <header class="file-head">
              <span class="fname" title={file.path}>
                {file.path.split('/').pop()}
              </span>
              <span class="fdir">
                {file.path.split('/').slice(0, -1).join('/')}
              </span>
              <span class="grow"></span>
              <span class="counts">
                <span class="added">+{file.added}</span>
                <span class="removed">−{file.removed}</span>
              </span>
            </header>
          {/if}
          <DiffView
            key={diffKey(windowId, file.path, partIndex)}
            path={file.path}
            change={partIndex}
            diff={file.diff}
            oncomment={oncomment &&
              ((range) => oncomment(file.path, partIndex, range))}
          />
        </section>
      {/each}
    {:else if mode === 'code'}
      {#if parsed.header && chosen !== 'raw'}
        <div class="header"><Markdown text={parsed.header} /></div>
      {/if}
      <div
        class="code"
        data-diff={diffKey(windowId, parsed.fileName, -1)}
        bind:this={container}
      ></div>
    {:else}
      {#if parsed.header}
        <p class="description">{parsed.header}</p>
      {/if}
      <div class="document"><Markdown text={parsed.body} /></div>
    {/if}
  </div>
</div>

<style>
  .display-view {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-width: 0;
    min-height: 0;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .toolbar {
    display: flex;
    flex: none;
    align-items: center;
    gap: 8px;
    padding: 6px 12px;
    background: var(--title-bar);
  }
  .grow {
    flex: 1;
  }
  .seg {
    display: inline-flex;
    gap: 2px;
    padding: 2px;
    background: var(--well);
    border-radius: 8px;
  }
  .seg button {
    padding: 2px 9px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: none;
    border: 0;
    border-radius: 6px;
    cursor: pointer;
  }
  .seg button.on {
    color: var(--text);
    background: var(--surface);
  }
  .tool-btn {
    padding: 2px 8px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--well);
    border: 0;
    border-radius: 6px;
    cursor: pointer;
  }
  .tool-btn:hover,
  .tool-btn[aria-pressed='true'] {
    color: var(--text);
    background: var(--selected);
  }
  .stream {
    flex: 1;
    min-height: 0;
    padding: 12px 16px 20px;
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  .header,
  .description {
    margin: 0 0 10px;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    line-height: 1.55;
  }
  .diff-card + .diff-card {
    margin-top: 12px;
  }
  .file-head {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 4px 2px 6px;
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .fname {
    font-weight: var(--weight-strong);
  }
  .fdir {
    min-width: 0;
    overflow: hidden;
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .counts {
    flex: none;
    font-variant-numeric: tabular-nums;
  }
  .added {
    color: var(--added);
  }
  .removed {
    color: var(--danger);
  }
  .code {
    overflow: hidden;
    border-radius: 10px;
  }
  .document {
    max-width: 74ch;
    padding: 2px 4px 16px;
    font-size: calc(var(--type-lg) * var(--canvas-scale));
    line-height: 1.65;
  }
  .quiet {
    margin: 24px 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-align: center;
  }
</style>
