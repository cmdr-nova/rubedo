<script lang="ts">
  import { onMount } from 'svelte';
  import { extensionTree, type ExtensionBranch } from './extension-tree';
  import { ApiError, listGlobalExtensions, patchSettingsGroup, readSettingsGroup, type GlobalExtension, type SettingsRead } from '../api';

  let { onbusy }: { onbusy?: (busy: boolean) => void } = $props();
  type Defaults = { defaults: Record<string, boolean> };
  let observed = $state.raw<SettingsRead<Defaults> | null>(null);
  let items = $state.raw<GlobalExtension[]>([]);
  let filter = $state('');
  let loading = $state(true);
  /** The extension whose toggle is being saved; only that control shows it. */
  let pending = $state<string | null>(null);
  let problem = $state('');
  let notice = $state('');
  let controller: AbortController | undefined;
  const tree = $derived(extensionTree(items, filter));

  onMount(() => { load(); return () => controller?.abort(); });
  $effect(() => { onbusy?.(pending !== null); });

  /** Reads the inventory again. Only the first read shows as loading: a
   * refresh after a save or from the button leaves the list as it is until
   * the new values arrive, so nothing dims or moves meanwhile. */
  async function load() {
    controller?.abort();
    const read = new AbortController();
    controller = read;
    if (!observed) loading = true;
    try {
      // Read the validator before the resolved inventory. An intervening
      // global change then makes the save stale instead of overwriting it.
      const defaults = await readSettingsGroup<Defaults>('extensions', read.signal);
      const inventory = await listGlobalExtensions(read.signal);
      if (!read.signal.aborted) { observed = defaults; items = inventory; }
    } catch (error) {
      if (!read.signal.aborted) problem = error instanceof Error ? error.message : String(error);
    } finally {
      if (!read.signal.aborted) loading = false;
    }
  }

  const names = (ids: string[]) => ids.length < 2 ? ids.join('') : `${ids.slice(0, -1).join(', ')} and ${ids.at(-1)}`;

  /** Why the daemon would refuse this toggle, said as what to do first. The
   * daemon still validates; this only words the common case for a person. */
  function blocked(item: GlobalExtension): string {
    if (item.enabled) {
      const dependents = items.filter((other) => other.enabled && other.id !== item.id && (other.requires ?? []).includes(item.id)).map((other) => other.id);
      if (dependents.length) return `${names(dependents)} ${dependents.length > 1 ? 'are' : 'is'} dependent on ${item.id}. Disable ${dependents.length > 1 ? 'them' : dependents[0]} first in order to disable ${item.id}.`;
    } else {
      const byId = new Map(items.map((other) => [other.id, other]));
      const missing = (item.requires ?? []).filter((id) => id !== item.id && byId.get(id)?.enabled === false);
      if (missing.length) return `${item.id} is dependent on ${names(missing)}. Enable ${names(missing)} first in order to enable ${item.id}.`;
    }
    return '';
  }

  async function apply(item: GlobalExtension) {
    if (!item || !observed || pending || loading) return;
    notice = '';
    problem = blocked(item);
    if (problem) return;
    pending = item.id;
    const enabled = !item.enabled;
    // Show the choice at once; the refresh below (or a failure's) settles it.
    items = items.map((other) => (other.id === item.id ? { ...other, enabled } : other));
    try {
      const result = await patchSettingsGroup<Defaults>('extensions', observed.etag, { defaults: { [item.id]: enabled } });
      observed = { etag: result.etag, value: result.value };
      notice = result.warnings.join(' ');
      await load();
    } catch (error) {
      if (error instanceof ApiError && error.status === 412) {
        await load();
        problem = 'The choices changed elsewhere. Review the refreshed list before toggling again; nothing was overwritten.';
      } else {
        problem = error instanceof Error ? error.message : String(error);
        await load();
      }
    } finally { pending = null; }
  }
</script>

{#snippet branch(node: ExtensionBranch)}
  <li>
    <article aria-label={`Extension ${node.item.id}`} class:context={node.context}>
      <div class="heading"><h3>{node.item.id}</h3>{#if node.item.quarantined}<span class="badge">quarantined</span>{/if}<button class="toggle" class:enabled={node.item.enabled} aria-pressed={node.item.enabled} aria-label={`${node.item.enabled ? 'Disable' : 'Enable'} ${node.item.id} globally`} aria-busy={pending === node.item.id} disabled={loading || node.item.quarantined} onclick={() => apply(node.item)}>{node.item.enabled ? 'on' : 'off'}</button></div>
      <p class="muted">{node.item.description}</p>
      {#if node.additional.length}<p class="additional">also requires {node.additional.join(', ')}</p>{/if}
      {#if node.item.diagnostic}<p class="bad-text">{node.item.diagnostic}</p>{/if}
    </article>
    {#if node.children.length}<ul class="children">{#each node.children as child (child.item.id)}{@render branch(child)}{/each}</ul>{/if}
  </li>
{/snippet}

<div class="pane">
  <p class="muted">Global defaults for new sessions. Existing sessions pick up changes when reloaded.</p>
  <div class="toolbar">
    <label><span>Filter extensions</span><input type="search" bind:value={filter} placeholder="name or description" spellcheck="false" /></label>
    <button onclick={() => { problem = ''; load(); }} disabled={loading || pending !== null}>Refresh</button>
  </div>
  {#if notice}<div class="banner" role="status" aria-label="Extension warnings">{notice}</div>{/if}
  {#if problem}<div class="banner bad" role="alert">{problem}</div>{/if}
  {#if loading && !observed}<p class="muted">Loading extensions…</p>
  {:else if observed}
    <p class="count">{tree.matches} of {items.length} extensions</p>
    <ul class="threads" aria-label="Extension dependencies">{#each tree.roots as root (root.item.id)}{@render branch(root)}{:else}<li class="muted">{filter.trim() ? 'No extensions match this filter.' : 'No installed extensions were reported.'}</li>{/each}</ul>
  {/if}
</div>

<style>
  .pane { display: flex; flex-direction: column; gap: 14px; color: var(--text); font-size: calc(13px * var(--ui-scale, 1)); }
  p, h3 { margin: 0; } .muted, .count { color: var(--muted); } .count { font-size: .9em; }
  .toolbar { display: flex; align-items: end; gap: 10px; } label { flex: 1; display: flex; flex-direction: column; gap: 6px; min-width: 0; } label > span { color: var(--muted); font-size: .9em; }
  input, button { font: inherit; color: var(--text); background: var(--field); border: 1px solid var(--selected); border-radius: 6px; padding: 6px 10px; min-width: 0; }
  button { cursor: pointer; } button:disabled { opacity: .5; cursor: default; } button:focus-visible, input:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  .heading { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; }
  article { display: flex; flex-direction: column; gap: 8px; padding: 14px; border: 1px solid var(--selected); border-radius: 8px; background: var(--surface); overflow-wrap: anywhere; }
  h3 { font-size: 1em; } .toggle { margin-left: auto; min-width: 42px; } button.enabled { color: var(--accent); background: var(--open-tint); border-color: transparent; } .toggle[aria-busy='true'] { opacity: .6; cursor: progress; }
  .badge { font-size: .8em; color: var(--danger); } .bad-text { color: var(--danger); } .banner { padding: 12px; border: 1px solid var(--selected); border-radius: 8px; } .bad { border-color: var(--danger); }
  ul { list-style: none; margin: 0; padding: 0; min-width: 0; } li { position: relative; min-width: 0; } li + li { margin-top: 10px; }
  /* Threads: each child draws its own elbow, from the card or sibling above
     down to its heading, curving into its card; only a child with a sibling
     after it carries the line on, so the thread ends at the last one. */
  .children { --indent: 22px; --elbow: 29px; --gap: 10px; margin: var(--gap) 0 0 16px; padding-left: var(--indent); }
  .children > li::before, .children > li:not(:last-child)::after { content: ''; position: absolute; left: calc(-1 * var(--indent)); border: 0 solid var(--faint); pointer-events: none; }
  .children > li::before { top: calc(-1 * var(--gap)); height: calc(var(--gap) + var(--elbow)); width: var(--indent); border-left-width: 1.5px; border-bottom-width: 1.5px; border-bottom-left-radius: 10px; }
  .children > li:not(:last-child)::after { top: var(--elbow); bottom: 0; border-left-width: 1.5px; }
  .children > li:has(> article:hover)::before { border-color: var(--muted); }
  .additional { color: var(--faint); font-size: .85em; } .context h3 { color: var(--muted); }
  @container settings (max-width: 620px) { .children { --indent: 14px; margin-left: 8px; } }
  @media (max-width: 760px) { input { font-size: max(16px, calc(13px * var(--ui-scale, 1))); } }
</style>
