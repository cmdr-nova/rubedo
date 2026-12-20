import type { Component } from 'svelte';
import type { Window, WindowProps, WindowType } from '../board/board.svelte';
import { lazy } from '../ui/lazy';

/** The windows a page has from the start; WindowSlot imports them directly. */
export type Eager = 'session' | 'note' | 'chip';

/** A Svelte component that mounts one kind of window. */
export type WindowComponent<K extends WindowType = WindowType> = Component<
  WindowProps<Extract<Window, { type: K }>>
>;

/**
 * Every other window's component, loaded the first time one is opened, so a
 * page that shows only chats never fetches the terminal, the diff highlighter
 * or settings.
 */
export const loaders: {
  [K in Exclude<WindowType, Eager>]: () => Promise<WindowComponent<K>>;
} = {
  review: lazy(() => import('./ReviewNode.svelte')),
  terminal: lazy(() => import('./TerminalNode.svelte')),
  command: lazy(() => import('./ShellCommandNode.svelte')),
  trace: lazy(() => import('./TraceNode.svelte')),
  agents: lazy(() => import('./AgentsNode.svelte')),
  extensions: lazy(() => import('./ExtensionsNode.svelte')),
  usage: lazy(() => import('./UsageNode.svelte')),
  stats: lazy(() => import('./StatsNode.svelte')),
  artifact: lazy(() => import('./ArtifactNode.svelte')),
  display: lazy(() => import('./DisplayNode.svelte')),
  pty: lazy(() => import('./PtyNode.svelte')),
  browser: lazy(() => import('./BrowserNode.svelte')),
  settings: lazy(() => import('./SettingsNode.svelte')),
};
