<script lang="ts">
  import ShellDelivery from './ShellDelivery.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import {
    copyText,
    readShellOutput,
    stopShellCommand,
    type ShellCommand as CommandRecord,
  } from '../api';
  import { fullStamp, stamp } from '../ui/format';
  let {
    sessionId,
    command,
    at,
    onopen,
    openLabel = 'Open command output',
  }: {
    sessionId: string;
    command: CommandRecord;
    at?: number;
    onopen?: () => void;
    openLabel?: string;
  } = $props();
  let expanded = $state(false);
  let output = $state('');
  let next = $state<number | null>(null);
  let paged = $state(false);
  let loading = $state(false);
  let error = $state('');
  let stopping = $state(false);
  let copied = $state(false);
  let root = $state<HTMLElement>();
  let asleep = $state(false);
  let pre = $state<HTMLPreElement>();
  let clipped = $state(false);
  const captured = $derived(new TextEncoder().encode(output).length);
  // Bound work as well as height: a minified response may be one enormous line.
  const preview = $derived(
    output
      .slice(0, 4096)
      .replace(/[\uD800-\uDBFF]$/, '')
      .split(/\r?\n/, 5)
      .join('\n'),
  );
  const expandable = $derived(
    expanded || clipped || output.length > preview.length || next !== null,
  );
  const completed = $derived(command.status === 'completed');
  const success = $derived(completed && command.exit_code === 0);
  const failed = $derived(
    command.status === 'failed' ||
      (completed && command.exit_code !== null && command.exit_code !== 0),
  );
  const statusTitle = $derived(
    `${command.status}${command.exit_code !== null ? ` · exit ${command.exit_code}` : ''}`,
  );
  const partial = $derived(captured < command.output_bytes);

  $effect(() => {
    if (!paged && !loading) output = command.output ?? '';
    next = command.output_bytes > captured ? captured : null;
  });
  $effect(() => {
    if (!pre) return;
    const element = pre;
    // Remeasure after text changes and pane/phone resizing, not on a timer.
    preview;
    expanded;
    const measure = () =>
      (clipped = element.scrollHeight > element.clientHeight + 1);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  });
  $effect(() => {
    if (!root || command.status !== 'running') return void (asleep = false);
    const watcher = new IntersectionObserver(([entry]) => {
      asleep = !entry.isIntersecting;
    });
    watcher.observe(root);
    return () => watcher.disconnect();
  });
  $effect(() => {
    if (!copied) return;
    const timer = setTimeout(() => (copied = false), 1500);
    return () => clearTimeout(timer);
  });

  function size(bytes: number): string {
    return bytes < 1024
      ? `${bytes} B`
      : bytes < 1024 * 1024
        ? `${(bytes / 1024).toFixed(1)} KiB`
        : `${(bytes / (1024 * 1024)).toFixed(1)} MiB`;
  }
  async function copy() {
    error = '';
    try {
      await copyText(command.command);
      copied = true;
    } catch (reason) {
      error = String((reason as Error).message ?? reason);
    }
  }
  async function more() {
    if (loading || next === null) return;
    loading = true;
    paged = true;
    error = '';
    try {
      const page = await readShellOutput(sessionId, command.id, next);
      output += page.text;
      next = page.next_offset;
    } catch (reason) {
      error = String((reason as Error).message ?? reason);
    } finally {
      loading = false;
    }
  }
  async function stop() {
    stopping = true;
    error = '';
    try {
      await stopShellCommand(sessionId, command.id);
    } catch (reason) {
      error = String((reason as Error).message ?? reason);
    } finally {
      stopping = false;
    }
  }
</script>

<section
  class="shell-entry"
  class:asleep
  bind:this={root}
  aria-label="Shell command"
>
  <div class="author"><Icon name="user" size={12} />you</div>
  <div class="well">
    <div class="command-head">
      <span class="prompt">$</span><code>{command.command}</code>
      <div class="command-meta">
        <span
          class="status"
          class:success
          class:failed
          class:running={command.status === 'running'}
          role="status"
          aria-label={statusTitle}
          title={statusTitle}
        >
          {#if command.status === 'running'}<span class="running-dot"
            ></span>{:else if completed && !failed}<Icon
              name="check"
              size={12}
            />{:else}<Icon name="x" size={12} />{/if}
        </span>
        <span class="tools">
          {#if command.status === 'running'}<Button
              variant="danger"
              size="sm"
              icon="square"
              label="Stop command"
              title="Stop command"
              class="stop"
              busy={stopping}
              disabled={stopping}
              onclick={stop}
            />{/if}
          {#if onopen}<Button
              variant="ghost"
              size="sm"
              icon="external-link"
              label={openLabel}
              title={openLabel}
              onclick={onopen}
            />{/if}
          <Button
            variant="ghost"
            size="sm"
            icon={copied ? 'check' : 'copy'}
            label="Copy command"
            title={copied ? 'Copied' : 'Copy command'}
            class="copy-command"
            onclick={copy}
          />
        </span>
      </div>
    </div>
    {#if output}
      <!-- svelte-ignore a11y_no_noninteractive_tabindex (expanded output must be keyboard-scrollable) -->
      <pre
        role="region"
        bind:this={pre}
        class:expanded
        tabindex={expanded ? 0 : undefined}
        aria-label="Command output">{expanded ? output : preview}</pre>
    {:else}
      <p class="empty">
        {command.status === 'running' ? 'Waiting for output…' : 'No output.'}
      </p>
    {/if}
    {#if command.error}<p class="error">{command.error}</p>{/if}
    {#if command.truncated}<p class="warning">
        Output past 16 MiB is missing; later output was not kept.
      </p>{/if}
    {#if error}<p class="error" role="alert">{error}</p>{/if}
    {#if output || next !== null || command.output_bytes > 0}
      <div class="actions">
        {#if expandable}<Button
            variant="ghost"
            size="sm"
            aria-expanded={expanded}
            onclick={() => (expanded = !expanded)}
          >
            <Icon name="chevron-down" class={expanded ? 'up' : ''} />
            {expanded ? 'Collapse' : 'Expand output'}
          </Button>{/if}
        {#if expanded && next !== null}<Button
            variant="ghost"
            size="sm"
            busy={loading}
            disabled={loading}
            onclick={more}
          >
            Load more output
          </Button>{/if}
        {#if command.output_bytes > 0}<span class="bytes">
            {partial ? `${size(captured)} of ` : ''}{size(command.output_bytes)}
          </span>{/if}
      </div>
    {/if}
  </div>
  {#if at || (command.status !== 'running' && (command.delivery === 'pending' || command.delivery === 'delivered'))}
    <div class="shell-foot">
      <ShellDelivery {command} />
      {#if at}<time
          class="stamp"
          datetime={new Date(at).toISOString()}
          title={fullStamp(at)}
        >
          {stamp(at)}
        </time>{/if}
    </div>
  {/if}
</section>

<style>
  .shell-entry {
    width: min(100%, 760px);
    min-width: 0;
    align-self: flex-start;
    color: var(--text);
    font: calc(var(--type-sm) * var(--canvas-scale)) / 1.6 var(--mono);
  }
  .author :global(.icon) {
    margin-inline-start: -2px;
  }
  .author {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    margin-bottom: var(--space-3);
    color: var(--you);
    font: var(--weight-strong) calc(var(--type-sm) * var(--canvas-scale)) / 1.5
      var(--sans);
  }
  /* The command and what it printed, in the code block's well. */
  .well {
    min-width: 0;
    padding: var(--space-3) var(--space-3) var(--space-3) var(--space-5);
    color: var(--code-text);
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
  }
  .command-head {
    display: flex;
    align-items: flex-start;
    gap: var(--space-4);
    min-width: 0;
  }
  .prompt {
    padding-top: 2px;
    color: var(--accent);
    user-select: none;
  }
  code {
    flex: 1;
    min-width: 0;
    padding-top: 2px;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    font: inherit;
  }
  /* The status icon sits close to the buttons; the buttons abut, so their
     glyphs keep an even spacing. */
  .command-meta {
    display: flex;
    flex: none;
    align-items: center;
    font-family: var(--sans);
  }
  .tools {
    display: flex;
    margin-inline-start: 4px;
  }
  /* Stop joins the quiet icon buttons but keeps the danger color. */
  .tools :global(.stop) {
    background: transparent;
    box-shadow: none;
  }
  .status {
    display: inline-flex;
    flex: none;
    align-items: center;
    justify-content: center;
    width: 14px;
    height: 19px;
    color: var(--muted);
  }
  .success :global(.icon) {
    color: var(--success);
  }
  .failed {
    color: var(--danger);
  }
  .running {
    color: var(--accent);
  }
  .running-dot {
    width: 5px;
    height: 5px;
    border-radius: 50%;
    background: currentColor;
    animation: pulse 1.5s ease-in-out infinite;
  }
  .asleep .running-dot {
    animation-play-state: paused;
  }
  pre {
    margin: var(--space-3) var(--space-3) 0 0;
    padding: 0;
    max-height: 8em;
    overflow: hidden;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    color: var(--code-comment);
    font: inherit;
    tab-size: 2;
  }
  pre.expanded {
    max-height: min(55vh, 520px);
    overflow: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  .empty {
    margin: var(--space-3) 0 0;
    color: var(--muted);
    font: inherit;
  }
  /* The buttons abut and hang so the first glyph meets the code's edge. */
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    margin: var(--space-3) 0 0 -10.64px;
    font-family: var(--sans);
  }
  .actions :global(.up) {
    transform: rotate(180deg);
  }
  .bytes {
    margin-inline: auto var(--space-3);
    color: var(--muted);
    font: calc(var(--type-xs) * var(--canvas-scale)) / 1.5 var(--sans);
    font-variant-numeric: tabular-nums;
  }
  .shell-foot {
    display: flex;
    align-items: center;
    justify-content: flex-end;
    gap: var(--space-3);
    margin-top: var(--space-2);
    color: var(--muted);
    font: calc(var(--type-sm) * var(--canvas-scale)) / 1.5 var(--sans);
  }
  .stamp {
    color: var(--muted);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .error,
  .warning {
    margin: var(--space-3) 0 0;
    overflow-wrap: anywhere;
    font: calc(var(--type-sm) * var(--canvas-scale)) / 1.6 var(--sans);
  }
  .error {
    color: var(--danger);
  }
  .warning {
    color: var(--muted);
  }
  @keyframes pulse {
    50% {
      opacity: 0.35;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .running-dot {
      animation: none;
    }
  }
</style>
