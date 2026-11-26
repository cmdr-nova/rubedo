<script lang="ts">
  import BrowserSettings from './settings/BrowserSettings.svelte';
  import AccountsSettings from './settings/AccountsSettings.svelte';
  import ConfigurationSettings from './settings/ConfigurationSettings.svelte';
  import ToolSignIns from './settings/ToolSignIns.svelte';
  import McpSettings from './settings/McpSettings.svelte';
  import { mcp } from './settings/mcp.svelte';
  import { settingsNav } from './settingsNav.svelte';
  import ExtensionsView from './views/ExtensionsView.svelte';
  import { sessions } from './sessions.svelte';
  import WebSearchSettings from './settings/WebSearchSettings.svelte';
  import WebhooksSettings from './settings/WebhooksSettings.svelte';
  import DiscordSettings from './settings/DiscordSettings.svelte';

  let {
    onclose,
    showHeader = false,
  }: { onclose: () => void; showHeader?: boolean } = $props();
  const groups = [
    {
      label: 'connections',
      scope: 'shared daemon',
      sections: [
        { id: 'accounts', label: 'providers' },
        { id: 'tool-sign-ins', label: 'tool sign-ins' },
        { id: 'mcp', label: 'MCP servers' },
        { id: 'discord', label: 'Discord' },
        { id: 'webhooks', label: 'webhooks' },
      ],
    },
    {
      label: 'agent',
      scope: 'shared daemon',
      sections: [
        { id: 'extensions', label: 'extensions' },
        { id: 'configuration', label: 'extension settings' },
        { id: 'web-search', label: 'web search' },
      ],
    },
    {
      label: 'preferences',
      scope: 'this browser',
      sections: [
        { id: 'appearance', label: 'appearance' },
        { id: 'layout', label: 'layout' },
        { id: 'notifications', label: 'notifications' },
      ],
    },
  ] as const;
  type Section = (typeof groups)[number]['sections'][number]['id'];
  let selected = $state<Section>('accounts');
  let visited = $state<Section[]>(['accounts']);
  let content = $state<HTMLElement>();
  let configurationSaving = $state(false);
  let extensionsSaving = $state(false);
  /** The session whose own extension choices the extensions tab shows too; none shows the global defaults alone. */
  let extensionsSession = $state('');
  const pickedSession = $derived(
    sessions.byId.has(extensionsSession) ? extensionsSession : undefined,
  );
  const saving = $derived(configurationSaving || extensionsSaving);
  let configurationDirty = $state(false);
  let confirming = $state(false);
  let confirmation = $state<HTMLElement>();
  const group = $derived(
    groups.find((g) => g.sections.some((s) => s.id === selected))!,
  );
  const current = $derived(group.sections.find((s) => s.id === selected)!);
  const dirty = $derived(configurationDirty);

  function choose(id: Section) {
    selected = id;
    if (!visited.includes(id)) visited = [...visited, id];
    confirming = false;
    content?.scrollTo({ top: 0 });
  }

  // Another surface (the palette) can ask to open Settings on a section.
  $effect(() => {
    if (settingsNav.request) {
      const id = settingsNav.request;
      if (groups.some((g) => g.sections.some((s) => s.id === id)))
        choose(id as Section);
      settingsNav.request = null;
    }
  });

  export function canClose(): boolean {
    if (saving) return false;
    if (dirty || mcp.formDirty) {
      confirming = true;
      content?.scrollTo({ top: 0 });
      return false;
    }
    return true;
  }

  export function requestClose() {
    if (canClose()) onclose();
  }

  $effect(() => {
    if (confirming) confirmation?.querySelector<HTMLElement>('button')?.focus();
  });

  // Editing a field or using section controls must not run canvas shortcuts.
  function keydown(event: KeyboardEvent) {
    if (event.ctrlKey || event.metaKey) return;
    if (event.key === 'Escape' && !confirming) return;
    event.stopPropagation();
    if (event.key === 'Escape') confirming = false;
  }
</script>

{#snippet sessionPicker()}
  <label class="session-pick">
    <span>session</span>
    <select bind:value={extensionsSession} disabled={extensionsSaving}>
      <option value="">none</option>
      {#each sessions.list as session (session.id)}<option value={session.id}
          >{session.name || 'untitled session'}</option
        >{/each}
    </select>
  </label>
{/snippet}

<!-- svelte-ignore a11y_no_noninteractive_element_interactions (only prevents canvas shortcuts while editing) -->
<section class="settings" aria-label="Settings" onkeydown={keydown}>
  <div class="page" class:with-header={showHeader}>
    {#if showHeader}<header>
        <div class="identity">
          <span class="spark" aria-hidden="true">✦</span>
          <h1 id="settings-title">settings</h1>
        </div>
        {#if saving}<span class="saving" role="status">saving settings…</span
          >{/if}
        <button
          class="close"
          disabled={saving}
          onclick={requestClose}
          aria-label="Close settings"
          title="Close settings (Esc)">×</button
        >
      </header>{/if}
    <nav class="nowheel holds-wheel" aria-label="Settings sections">
      {#each groups as group (group.label)}
        <div class="nav-group" role="group" aria-label={group.label}>
          <p class="nav-label">{group.label}</p>
          {#each group.sections as section (section.id)}
            <button
              aria-current={selected === section.id ? 'page' : undefined}
              onclick={() => choose(section.id)}
            >
              {section.label}
              {#if section.id === 'mcp' && mcp.attention.length}<span
                  class="count"
                  aria-hidden="true">{mcp.attention.length}</span
                ><span class="visually-hidden"
                  >, {mcp.attention.length} need sign-in</span
                >{/if}
              {#if section.id === 'configuration' && configurationDirty}<span
                  class="draft"
                  aria-label="unsaved changes">●</span
                >{/if}
            </button>
          {/each}
        </div>
      {/each}
      <select
        class="section-picker"
        aria-label="settings section"
        value={selected}
        onchange={(event) => choose(event.currentTarget.value as Section)}
      >
        {#each groups as group (group.label)}
          <optgroup label={group.label}>
            {#each group.sections as section (section.id)}
              <option value={section.id}
                >{section.label}{section.id === 'configuration' &&
                configurationDirty
                  ? ' · unsaved changes'
                  : ''}{section.id === 'mcp' && mcp.attention.length
                  ? ' · ' + mcp.attention.length + ' need sign-in'
                  : ''}</option
              >
            {/each}
          </optgroup>
        {/each}
      </select>
    </nav>
    <div
      class="content nowheel"
      class:fill={selected === 'extensions'}
      bind:this={content}
    >
      <div class="section-heading">
        <span class="scope">{group.scope}</span>
        <h2>{current.label}</h2>
      </div>
      {#if confirming}
        <div class="confirmation" role="alert" bind:this={confirmation}>
          <strong>leave unsaved changes behind?</strong>
          <p>
            Your unsaved edits will be lost. Browser preferences are already
            kept.
          </p>
          <div class="confirmation-actions">
            <button onclick={() => (confirming = false)}>keep editing</button>
            <button class="discard" onclick={onclose}
              >discard changes and close</button
            >
          </div>
        </div>
      {/if}
      {#if selected === 'appearance' || selected === 'layout' || selected === 'notifications'}
        <BrowserSettings section={selected} />
      {/if}
      {#if visited.includes('extensions')}
        <section
          class="fill"
          hidden={selected !== 'extensions'}
          aria-label="Extension selection"
        >
          <ExtensionsView
            sessionId={pickedSession}
            onbusy={(value) => (extensionsSaving = value)}
            below={sessionPicker}
          />
        </section>
      {/if}
      {#if visited.includes('accounts')}
        <section hidden={selected !== 'accounts'} aria-label="providers">
          <AccountsSettings active={selected === 'accounts'} />
        </section>
      {/if}
      {#if visited.includes('tool-sign-ins')}
        <section
          hidden={selected !== 'tool-sign-ins'}
          aria-label="tool sign-ins"
        >
          <ToolSignIns active={selected === 'tool-sign-ins'} />
        </section>
      {/if}
      {#if visited.includes('web-search')}
        <section
          hidden={selected !== 'web-search'}
          aria-label="Web search providers"
        >
          <WebSearchSettings
            active={selected === 'web-search'}
            onopen={choose}
          />
        </section>
      {/if}
      {#if visited.includes('configuration')}
        <section
          hidden={selected !== 'configuration'}
          aria-label="Daemon extension config"
        >
          <ConfigurationSettings
            scrollRoot={content}
            ondirty={(value) => (configurationDirty = value)}
            onbusy={(value) => (configurationSaving = value)}
          />
        </section>
      {/if}
      {#if visited.includes('webhooks')}
        <section hidden={selected !== 'webhooks'} aria-label="Webhooks">
          <WebhooksSettings active={selected === 'webhooks'} onopen={choose} />
        </section>
      {/if}
      {#if visited.includes('discord')}
        <section hidden={selected !== 'discord'} aria-label="Discord bots">
          <DiscordSettings active={selected === 'discord'} onopen={choose} />
        </section>
      {/if}
      {#if visited.includes('mcp')}
        <section hidden={selected !== 'mcp'} aria-label="MCP servers">
          <McpSettings active={selected === 'mcp'} onopen={choose} />
        </section>
      {/if}
    </div>
  </div>
</section>

<style>
  .settings {
    height: 100%;
    min-height: 0;
    container: settings / inline-size;
    color: var(--text);
    background: var(--surface);
  }
  .page {
    display: grid;
    grid-template: minmax(0, 1fr) / 180px minmax(0, 1fr);
    height: 100%;
  }
  .page.with-header {
    grid-template-rows: 66px minmax(0, 1fr);
  }
  header {
    grid-column: 1 / -1;
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 0 24px;
    border-bottom: 1px solid var(--selected);
  }
  .identity {
    display: flex;
    align-items: center;
    gap: 10px;
  }
  .spark {
    color: var(--accent);
    font-size: var(--type-3xl);
  }
  h1 {
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
    margin: 0;
    letter-spacing: -0.03em;
  }
  button {
    color: inherit;
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    cursor: pointer;
    border: 0;
  }
  button:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .close {
    width: 34px;
    height: 34px;
    border-radius: 9px;
    background: var(--field);
    font-size: var(--type-3xl);
    line-height: 1;
  }
  .saving {
    margin-left: auto;
    margin-right: 12px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .close:disabled {
    opacity: 0.4;
    cursor: default;
  }
  .close:hover {
    background: var(--selected);
  }
  nav {
    display: flex;
    flex-direction: column;
    padding: 18px 14px;
    gap: 18px;
    background: var(--rail);
    overflow-y: auto;
  }
  .nav-label {
    margin: 0 12px 4px;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    letter-spacing: 0.04em;
  }
  .section-picker {
    display: none;
  }
  nav button {
    display: flex;
    align-items: center;
    gap: 8px;
    width: 100%;
    padding: 7px 12px;
    text-align: left;
    border-radius: 8px;
    background: transparent;
  }
  nav button:hover {
    background: var(--hover);
  }
  nav button[aria-current='page'] {
    color: var(--accent);
    background: var(--open-tint);
    font-weight: var(--weight-strong);
  }
  .draft {
    margin-left: auto;
    color: var(--accent);
    font-size: var(--type-2xs);
  }
  .visually-hidden {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  .count {
    margin-left: auto;
    min-width: 18px;
    padding: 0 5px;
    border-radius: 999px;
    background: var(--danger);
    color: var(--surface);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    text-align: center;
  }
  /* Sections' sticky footers (Save/Revert) span this padding, so they read it. */
  .content {
    --content-pad-x: 40px;
    --content-pad-bottom: 48px;
    min-width: 0;
    padding: 34px var(--content-pad-x) var(--content-pad-bottom);
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  /* The extensions list scrolls inside itself (sticky shelf headings), so the
     page gives it the height left under the section heading. */
  .content.fill {
    display: flex;
    flex-direction: column;
    overflow: hidden;
    padding-top: 22px;
    padding-bottom: 0;
  }
  .content.fill .section-heading {
    margin-bottom: 4px;
  }
  /* The list pads itself by 18px; pull it out so its rows line up with the heading. */
  section.fill:not([hidden]) {
    flex: 1;
    min-height: 0;
    margin: 0 -18px;
  }
  .session-pick {
    display: flex;
    align-items: center;
    gap: 10px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .session-pick select {
    flex: 1;
    min-width: 0;
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 0;
    border-radius: 8px;
    padding: 8px 10px;
  }
  .session-pick select:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .scope {
    display: inline-block;
    padding: 4px 7px;
    border-radius: 5px;
    background: var(--field);
    color: var(--muted);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
  }
  h2 {
    margin: 14px 0 6px;
    font-size: calc(var(--type-3xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
    letter-spacing: -0.035em;
  }
  .section-heading {
    margin-bottom: 26px;
  }

  .confirmation {
    margin-bottom: 24px;
    padding: 16px;
    border: 1px solid var(--danger);
    border-radius: 10px;
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .confirmation p {
    color: var(--muted);
    line-height: 1.5;
  }
  .confirmation-actions {
    display: flex;
    flex-wrap: wrap;
    gap: 8px;
  }
  .confirmation button {
    padding: 8px 12px;
    background: var(--field);
    border-radius: 7px;
  }
  .confirmation .discard {
    color: var(--danger);
  }
  @container settings (max-width: 700px) {
    .page {
      grid-template: auto minmax(0, 1fr) / minmax(0, 1fr);
    }
    .page.with-header {
      grid-template-rows: auto auto minmax(0, 1fr);
    }
    header {
      padding: max(14px, env(safe-area-inset-top)) 18px 14px;
    }
    nav {
      display: block;
      padding: 10px 16px;
      border-bottom: 1px solid var(--selected);
    }
    .nav-group {
      display: none;
    }
    .section-picker {
      display: block;
      width: 100%;
      min-height: 40px;
      padding: 6px 10px;
      color: var(--text);
      background: var(--field);
      border: 1px solid var(--selected);
      border-radius: 8px;
      font: inherit;
    }
    .section-picker:focus-visible {
      outline: 2px solid var(--accent);
      outline-offset: 2px;
    }
    .content {
      --content-pad-x: 22px;
      --content-pad-bottom: max(32px, env(safe-area-inset-bottom));
      padding-top: 24px;
    }
    h2 {
      font-size: calc(var(--type-3xl) * var(--ui-scale));
    }
  }
</style>
