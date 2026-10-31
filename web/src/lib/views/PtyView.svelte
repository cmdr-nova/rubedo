<script lang="ts">
  import { onMount, tick } from 'svelte';
  import { Terminal } from '@xterm/xterm';
  import { FitAddon } from '@xterm/addon-fit';
  import { WebLinksAddon } from '@xterm/addon-web-links';
  import '@xterm/xterm/css/xterm.css';
  import { PtyClient, type TerminalReady } from '../terminals.svelte';
  import { prefs } from '../prefs.svelte';
  import { option } from '../keys';

  let {
    terminalId,
    cwd = '',
    sessionId = '',
    onready,
    onexit,
  }: {
    terminalId: string;
    cwd?: string;
    sessionId?: string;
    onready?: (ready: TerminalReady) => void;
    onexit?: (code: number) => void;
  } = $props();

  let container = $state<HTMLElement>();
  let term: Terminal | null = null;
  let fitAddon: FitAddon | null = null;
  let client: PtyClient | null = null;

  let cols = $state(80);
  let rows = $state(24);
  let running = $state(true);
  let exitCode = $state<number | null>(null);
  let shell = $state('sh');
  // svelte-ignore state_referenced_locally
  let currentCwd = $state(cwd);
  let error = $state<string | null>(null);

  function resolveTheme() {
    if (!container) return undefined;
    const style = getComputedStyle(container);
    const well = style.getPropertyValue('--well').trim() || '#161217';
    const text = style.getPropertyValue('--text').trim() || '#e8e2eb';
    const accent = style.getPropertyValue('--accent').trim() || '#9d4edd';
    const surface = style.getPropertyValue('--surface').trim() || '#221a24';
    const danger = style.getPropertyValue('--danger').trim() || '#ef4444';
    const added = style.getPropertyValue('--added').trim() || '#10b981';
    const muted = style.getPropertyValue('--muted').trim() || '#a398a8';
    const shade = style.getPropertyValue('--shade').trim() || '#0a080b';

    return {
      background: well,
      foreground: text,
      cursor: accent,
      cursorAccent: surface,
      selectionBackground: 'rgba(157, 78, 221, 0.35)',
      selectionForeground: text,
      selectionInactiveBackground: 'rgba(157, 78, 221, 0.18)',
      black: shade,
      red: danger,
      green: added,
      yellow: '#f59e0b',
      blue: '#3b82f6',
      magenta: accent,
      cyan: '#06b6d4',
      white: text,
      brightBlack: muted,
      brightRed: danger,
      brightGreen: added,
      brightYellow: '#fbbf24',
      brightBlue: '#60a5fa',
      brightMagenta: accent,
      brightCyan: '#22d3ee',
      brightWhite: '#ffffff',
    };
  }

  function applyTheme() {
    if (!term || !container) return;
    const theme = resolveTheme();
    if (theme) term.options.theme = theme;
    if (prefs.fonts.code) term.options.fontFamily = prefs.fonts.code;
  }

  function fitTerminal() {
    if (!fitAddon || !term || !container) return;
    try {
      fitAddon.fit();
      if (term.cols !== cols || term.rows !== rows) {
        cols = term.cols;
        rows = term.rows;
        client?.resize(cols, rows);
      }
    } catch {}
  }

  export function restart() {
    if (!client) return;
    exitCode = null;
    running = true;
    term?.reset();
    client.restart(cols, rows);
    fitTerminal();
  }

  export function clear() {
    term?.clear();
  }

  export function interrupt() {
    client?.signal('SIGINT');
  }

  onMount(() => {
    if (!container) return;

    client = new PtyClient(terminalId, { cwd, sessionId, cols: 80, rows: 24 });

    const terminal = new Terminal({
      cursorBlink: true,
      cursorStyle: 'bar',
      cursorWidth: 2,
      fontFamily: prefs.fonts.code || 'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace',
      fontSize: 13,
      lineHeight: 1.35,
      allowTransparency: true,
      drawBoldTextInBrightColors: true,
      scrollback: 10000,
    });
    term = terminal;

    const fit = new FitAddon();
    fitAddon = fit;
    terminal.loadAddon(fit);
    terminal.loadAddon(new WebLinksAddon());

    terminal.open(container);
    applyTheme();

    // The shell gets every key, Esc and Tab too, so the app's keys need one
    // way out: ⌥Esc leaves the focus to the board, the window still selected.
    terminal.attachCustomKeyEventHandler((event) => {
      if (event.key !== 'Escape' || !event.altKey) return true;
      if (event.type === 'keydown') terminal.blur();
      return false;
    });

    terminal.onData((data) => {
      client?.sendInput(data);
    });

    terminal.onBinary((data) => {
      client?.sendInput(new Uint8Array(data.split('').map((c) => c.charCodeAt(0))));
    });

    client.onOutput((chunk) => {
      terminal.write(chunk);
    });

    client.onExit((code) => {
      running = false;
      exitCode = code;
      onexit?.(code);
    });

    client.connect();

    // Initial fit after next frame
    requestAnimationFrame(() => {
      fitTerminal();
      terminal.focus();
    });

    const observer = new ResizeObserver(() => {
      requestAnimationFrame(fitTerminal);
    });
    observer.observe(container);

    return () => {
      observer.disconnect();
      client?.dispose();
      terminal.dispose();
      term = null;
      fitAddon = null;
      client = null;
    };
  });

  // Follow client state reactively
  $effect(() => {
    if (!client) return;
    if (client.ready) {
      currentCwd = client.ready.cwd;
      shell = client.ready.shell;
      running = client.ready.state === 'running';
      if (client.ready.exit_code !== null) exitCode = client.ready.exit_code;
      onready?.(client.ready);
    }
    error = client.error;
  });

  // Follow theme changes
  $effect(() => {
    prefs.resolved;
    prefs.fonts.code;
    JSON.stringify(prefs.palettes[prefs.resolved]);
    // After the client's own variables have changed, which applyTheme reads.
    const frame = requestAnimationFrame(applyTheme);
    return () => cancelAnimationFrame(frame);
  });
</script>

<div class="pty-view holds-wheel">
  <div class="terminal-container" bind:this={container}></div>

  {#if error}
    <div class="error-banner">
      <span>(｡•︿•｡) {error}</span>
      <button class="retry-btn" onclick={restart}>retry</button>
    </div>
  {/if}

  {#if !running && exitCode !== null}
    <div class="exit-banner">
      <span>(・_・ ) process exited (code {exitCode})</span>
      <button class="restart-btn" onclick={restart}>restart shell</button>
    </div>
  {/if}

  <footer class="terminal-bar">
    <span class="dims">{cols} × {rows}</span>
    <div class="actions">
      <span class="leave">{option('esc')} leave</span>
      <button class="action-btn" title="Send Ctrl+C to running process" onclick={interrupt}>^C</button>
      <button class="action-btn" title="Clear terminal screen" onclick={clear}>clear</button>
      <button class="action-btn" title="Restart shell session" onclick={restart}>restart</button>
    </div>
  </footer>
</div>

<style>
  .pty-view {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    width: 100%;
    height: 100%;
    background: var(--well);
    overflow: hidden;
    border-radius: 0 0 14px 14px;
  }

  .terminal-container {
    position: relative;
    flex: 1;
    min-height: 0;
    width: 100%;
    overflow: hidden;
  }

  :global(.terminal-container .xterm) {
    position: absolute;
    inset: 0;
    padding: 8px 12px;
  }

  :global(.pty-view .xterm .xterm-viewport) {
    background-color: transparent !important;
    scrollbar-width: thin;
    overscroll-behavior: contain;
  }

  :global(.pty-view .xterm .xterm-screen) {
    /* crisp text rendering */
    -webkit-font-smoothing: subpixel-antialiased;
  }

  .error-banner,
  .exit-banner {
    position: absolute;
    top: 10px;
    right: 14px;
    z-index: 20;
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 6px 12px;
    font-size: calc(12px * var(--canvas-scale));
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 8px;
    box-shadow: var(--shadow);
    animation: fadeIn 150ms ease-out;
  }

  .error-banner {
    color: var(--danger);
    border-color: color-mix(in oklab, var(--danger) 30%, transparent);
  }

  .exit-banner {
    color: var(--muted);
  }

  .restart-btn,
  .retry-btn {
    height: 22px;
    padding: 0 8px;
    font: inherit;
    font-size: calc(11px * var(--canvas-scale));
    font-weight: 560;
    color: var(--surface);
    background: var(--accent);
    border: 0;
    border-radius: 5px;
    cursor: pointer;
    transition: opacity 120ms ease;
  }

  .restart-btn:hover,
  .retry-btn:hover {
    opacity: 0.9;
  }

  .terminal-bar {
    display: flex;
    flex: none;
    align-items: center;
    justify-content: space-between;
    height: 28px;
    padding: 0 12px;
    background: var(--title-bar);
    border-top: 1px solid color-mix(in oklab, var(--border) 40%, transparent);
    font-size: calc(11.5px * var(--canvas-scale));
    color: var(--muted);
    user-select: none;
  }

  .dims {
    font-variant-numeric: tabular-nums;
    opacity: 0.75;
  }

  .actions {
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .leave {
    margin-right: 4px;
    font-family: var(--mono);
    font-size: calc(10.5px * var(--canvas-scale));
    opacity: 0.75;
  }

  .action-btn {
    height: 20px;
    padding: 0 6px;
    font: inherit;
    font-size: calc(10.5px * var(--canvas-scale));
    font-family: var(--mono);
    color: var(--muted);
    background: none;
    border: 1px solid color-mix(in oklab, var(--border) 60%, transparent);
    border-radius: 4px;
    cursor: pointer;
    transition: all 120ms ease;
  }

  .action-btn:hover {
    color: var(--text);
    background: var(--hover);
    border-color: var(--border);
  }

  .action-btn:active {
    transform: scale(0.96);
  }

  @keyframes fadeIn {
    from {
      opacity: 0;
      transform: translateY(-4px);
    }
    to {
      opacity: 1;
      transform: translateY(0);
    }
  }
</style>
