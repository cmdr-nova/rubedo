<script lang="ts">
  import { tick } from 'svelte';
  import { copyText, stopShellCommand, type ShellCommand } from '../api';
  import { ShellOutput } from '../runtime/shell-commands.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';

  let {
    sessionId,
    commandId,
    oncommand,
  }: {
    sessionId: string;
    commandId: string;
    oncommand?: (command: ShellCommand) => void;
  } = $props();
  const output = $derived(new ShellOutput(sessionId, commandId));
  let scroller = $state<HTMLElement>();
  let pinned = true;
  let lastStart = 0;
  let lastFollowing = true;
  let stopping = $state(false);
  let copied = $state(false);
  let problem = $state('');
  const command = $derived(output.command);
  const status = $derived(
    command?.status === 'completed'
      ? `exit ${command.exit_code ?? '?'}`
      : command?.status === 'cancelled'
        ? 'stopped'
        : (command?.status ?? (output.problem ? 'unavailable' : 'loading…')),
  );
  const failed = $derived(
    command?.status === 'failed' ||
      (command?.status === 'completed' && command.exit_code !== 0),
  );
  const partial = $derived(
    output.start > 0 || output.end < (command?.output_bytes ?? 0),
  );

  $effect(() => {
    const current = output;
    current.watch();
    return () => current.dispose();
  });
  $effect(() => {
    if (command) oncommand?.(command);
  });
  $effect(() => {
    output.text;
    const start = output.start;
    const following = output.following;
    tick().then(() => {
      if (scroller) {
        if (!following && (start !== lastStart || lastFollowing))
          scroller.scrollTop = 0;
        else if (following && pinned)
          scroller.scrollTop = scroller.scrollHeight;
      }
      lastStart = start;
      lastFollowing = following;
    });
  });
  $effect(() => {
    if (!copied) return;
    const timer = setTimeout(() => (copied = false), 1500);
    return () => clearTimeout(timer);
  });

  async function copy() {
    problem = '';
    try {
      await copyText(output.text);
      copied = true;
    } catch (error) {
      problem = String((error as Error).message ?? error);
    }
  }
  async function stop() {
    stopping = true;
    problem = '';
    try {
      await stopShellCommand(sessionId, commandId);
      output.refresh();
    } catch (error) {
      problem = String((error as Error).message ?? error);
    } finally {
      stopping = false;
    }
  }
  function scrolled() {
    if (scroller)
      pinned =
        scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight < 24;
  }
  function latest() {
    pinned = true;
    output.latest();
  }
</script>

<div class="command-view">
  {#if command}<div class="intent">
      <span>$</span><code>{command.command}</code>
    </div>{/if}
  {#if command?.truncated}<p class="notice">
      Output past 16 MiB is missing; later output was not kept.
    </p>{/if}
  {#if command?.error}<p class="problem" role="alert">{command.error}</p>{/if}
  {#if output.problem || problem}
    <div class="failure" role="alert">
      <Icon name="circle-alert" />
      <span class="body">{output.problem || problem}</span>
      <Button size="sm" onclick={() => output.refresh()}>Retry</Button>
    </div>
  {/if}
  <!-- svelte-ignore a11y_no_noninteractive_tabindex (the output region must be keyboard-scrollable) -->
  <pre
    role="region"
    aria-label="Shell command output"
    tabindex="0"
    class="nowheel"
    bind:this={scroller}
    onscroll={scrolled}>{#if output.start > 0}<span class="quiet"
        >… {output.start.toLocaleString()} earlier bytes not shown
</span>{/if}{output.text}{#if !output.text && !output.problem}<span
        class="quiet"
        >{!command || output.loading
          ? 'Loading output…'
          : command.status === 'running'
            ? 'Waiting for output…'
            : 'No output.'}</span
      >{/if}</pre>
  <footer>
    <span
      class="status"
      class:failed
      role="status"
      title={command
        ? `${command.status}${command.exit_code !== null ? ` · exit ${command.exit_code}` : ''}`
        : undefined}
    >
      {status}
    </span>
    <span class="range" title="UTF-8 bytes currently shown">
      {output.start.toLocaleString()}–{output.end.toLocaleString()} of {(
        command?.output_bytes ?? 0
      ).toLocaleString()} B
    </span>
    {#if output.text}<Button
        variant="ghost"
        size="sm"
        icon={copied ? 'check' : 'copy'}
        onclick={copy}
        title={partial ? 'Copy loaded output' : 'Copy output'}
      >
        {copied ? 'Copied' : partial ? 'Copy loaded' : 'Copy'}
      </Button>{/if}
    {#if command?.status === 'running'}<Button
        variant="danger"
        size="sm"
        busy={stopping}
        onclick={stop}
      >
        Stop
      </Button>{/if}
  </footer>
  <nav aria-label="Command output pages">
    <Button
      variant="ghost"
      size="sm"
      disabled={output.loading || !command?.output_bytes}
      onclick={() => output.first()}
    >
      Read from start
    </Button>
    {#if !output.following}
      <Button
        variant="ghost"
        size="sm"
        icon="chevron-left"
        disabled={output.loading || output.start === 0}
        onclick={() => output.previous()}
      >
        Previous
      </Button>
      <Button
        variant="ghost"
        size="sm"
        disabled={output.loading || output.end >= (command?.output_bytes ?? 0)}
        onclick={() => output.next()}
      >
        Next<Icon name="chevron-right" />
      </Button>
    {/if}
    <span class="grow"></span>
    <Button
      variant="ghost"
      size="sm"
      icon="list-end"
      pressed={output.following}
      disabled={output.loading}
      onclick={latest}
    >
      {output.following ? 'Following latest' : 'Follow latest'}
    </Button>
  </nav>
</div>

<style>
  .command-view {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    min-width: 0;
    color: var(--text);
  }
  .intent {
    display: flex;
    flex: none;
    gap: var(--space-4);
    max-height: 6em;
    overflow: auto;
    padding: var(--space-5) var(--space-6);
    font: calc(var(--type-sm) * var(--canvas-scale)) / 1.5 var(--mono);
  }
  .intent > span {
    color: var(--accent);
  }
  code {
    min-width: 0;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    font: inherit;
  }
  /* The output is a code block filling the window: the well, code type. */
  pre {
    flex: 1;
    min-height: 0;
    margin: 0;
    padding: var(--space-5) var(--space-6);
    overflow: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    color: var(--code-text);
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    tab-size: 2;
    background: var(--well);
    font: calc(var(--type-sm) * var(--canvas-scale)) / 1.6 var(--mono);
  }
  pre:focus-visible {
    outline-offset: -2px;
  }
  .quiet {
    color: var(--code-comment);
  }
  .range {
    color: var(--muted);
  }
  footer,
  nav {
    display: flex;
    flex: none;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-2) var(--space-4);
    min-height: 40px;
    padding: var(--space-2) var(--space-6);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    border-top: 1px solid var(--line);
  }
  footer > :global(.btn:last-child),
  nav > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  nav > :global(.btn:first-child) {
    margin-inline-start: calc(-1 * var(--inset));
  }
  .range {
    margin-right: auto;
    font-variant-numeric: tabular-nums;
  }
  .grow {
    flex: 1;
  }
  .failed,
  .problem {
    color: var(--danger);
  }
  .notice,
  .problem {
    flex: none;
    margin: 0;
    padding: var(--space-4) var(--space-6);
    overflow-wrap: anywhere;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .notice {
    color: var(--muted);
  }
  /* Reading the output failed: the artifact's danger alert, its retry at the end. */
  .failure {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-5);
    margin: var(--space-4) var(--space-6);
    padding: 10px 12px;
    overflow-wrap: anywhere;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .failure > :global(.icon) {
    color: var(--danger);
  }
  .failure .body {
    flex: 1;
    min-width: 0;
  }
</style>
