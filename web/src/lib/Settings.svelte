<script lang="ts">
  import { onMount } from 'svelte';
  import {
    listGlobalExtensions,
    readAuth,
    type Auth,
    type DeclaredSettings,
    readSettingsGroup,
  } from './api';
  import { settingsPanes, type Destination } from './settings/panes';
  import SettingsHeading from './settings/SettingsHeading.svelte';
  import SettingsIcon from './settings/SettingsIcon.svelte';
  import BrowserSettings from './settings/BrowserSettings.svelte';
  import AccountsSettings from './settings/AccountsSettings.svelte';
  import ConfigurationSettings from './settings/ConfigurationSettings.svelte';
  import ToolSignIns from './settings/ToolSignIns.svelte';
  import { mcp } from './settings/mcp.svelte';
  import { settingsNav } from './settingsNav.svelte';
  import ExtensionsView from './views/ExtensionsView.svelte';
  import { sessions } from './sessions.svelte';

  let {
    onclose,
    showHeader = false,
  }: { onclose: () => void; showHeader?: boolean } = $props();
  let auth = $state.raw<Auth | null>(null);
  let available = $state.raw<Destination[]>([]);
  // An inventory refresh can remove a service while its form is being edited.
  let editingMcp = $state.raw<Destination>();
  const contributed = $derived(
    editingMcp && mcp.formDirty && !available.some((p) => p.id === 'mcp')
      ? [...available, editingMcp]
      : available,
  );
  let inventoryReady = $state(false);
  let inventoryError = $state('');
  let read: AbortController | undefined;
  async function refreshPanes() {
    read?.abort();
    const request = new AbortController();
    read = request;
    try {
      const [inventory, settings, accountResult] = await Promise.all([
        listGlobalExtensions(request.signal),
        readSettingsGroup<DeclaredSettings>(
          'extension_settings',
          request.signal,
        ),
        readAuth(request.signal).then(
          (value) => ({ value, error: '' }),
          (error) => ({ value: null, error: String(error) }),
        ),
      ]);
      if (!request.signal.aborted) {
        editingMcp = contributed.find((p) => p.id === 'mcp');
        if (accountResult.value) auth = accountResult.value;
        available = settingsPanes(inventory, settings.value.sections, auth);
        inventoryError = accountResult.error
          ? 'Couldn’t refresh tool accounts.'
          : '';
      }
    } catch (error) {
      if (!request.signal.aborted)
        inventoryError = 'Couldn’t load extensions. ' + String(error);
    } finally {
      if (!request.signal.aborted) inventoryReady = true;
    }
  }
  onMount(() => {
    void refreshPanes();
    window.addEventListener('focus', refreshPanes);
    return () => {
      read?.abort();
      window.removeEventListener('focus', refreshPanes);
    };
  });

  const groups = [
    {
      label: 'connections',
      scope: 'shared daemon',
      sections: [
        {
          id: 'accounts',
          label: 'providers',
          description: 'Subscriptions, API keys, and account rotation.',
        },
      ],
    },
    {
      label: 'agent',
      scope: 'shared daemon',
      sections: [
        { id: 'extension-directory', label: 'extensions', description: '' },
      ],
    },
    {
      label: 'preferences',
      scope: 'this browser',
      sections: [
        {
          id: 'appearance',
          label: 'appearance',
          description: 'Choose the theme, colours, and type for this browser.',
        },
        {
          id: 'layout',
          label: 'layout',
          description:
            'Choose how sessions and the canvas are arranged in this browser.',
        },
        {
          id: 'notifications',
          label: 'notifications',
          description: 'Control desktop alerts for sessions and agent mail.',
        },
      ],
    },
  ];
  const extensionTools = [
    { id: 'extensions', label: 'manage extensions', description: '' },
    { id: 'configuration', label: 'all settings', description: '' },
  ];
  let query = $state('');
  const matches = $derived(
    contributed.filter((pane) =>
      (pane.label + ' ' + pane.owner)
        .toLowerCase()
        .includes(query.trim().toLowerCase()),
    ),
  );
  let selected = $state('accounts');
  let visited = $state<string[]>(['accounts']);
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
  const extension = $derived(contributed.find((pane) => pane.id === selected));
  const showFields = $derived(
    selected === 'configuration' || !!extension?.hasFields,
  );
  // Keep one editor across panes so its drafts and ETag travel together.
  let editorOpened = $state(false);
  $effect(() => {
    if (showFields) editorOpened = true;
  });
  const navId = $derived(
    extension || extensionTools.some((p) => p.id === selected)
      ? 'extension-directory'
      : selected,
  );
  const group = $derived(
    groups.find((g) => g.sections.some((s) => s.id === navId)) ?? groups[0],
  );
  const current = $derived(
    extension ??
      extensionTools.find((p) => p.id === selected) ??
      group.sections.find((s) => s.id === selected) ??
      group.sections[0],
  );
  const paneFor = (owner: string) =>
    contributed.find((pane) => pane.owner === owner);
  const dirty = $derived(configurationDirty);

  function configureExtension(owner: string) {
    const pane = paneFor(owner);
    return pane ? () => choose(pane.id) : undefined;
  }

  function choose(id: string) {
    selected = id;
    if (!visited.includes(id)) visited = [...visited, id];
    confirming = false;
    content?.scrollTo({ top: 0 });
  }

  // Another surface (the palette) can ask to open Settings on a section.
  $effect(() => {
    if (settingsNav.request) {
      const id = settingsNav.request;
      const target = [
        ...groups.flatMap((g) => g.sections),
        ...extensionTools,
        ...contributed,
      ].find((s) => s.id === id);
      if (!target && !inventoryReady) return;
      choose(target?.id ?? 'extension-directory');
      settingsNav.request = null;
    }
  });

  $effect(() => {
    if (current.id !== selected) choose('extension-directory');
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
          {#each group.sections as section (section.id)}
            <button
              aria-current={navId === section.id ? 'page' : undefined}
              onclick={() => choose(section.id)}
            >
              <SettingsIcon name={section.id} />
              {section.label}
              {#if section.id === 'extension-directory' && configurationDirty}<span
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
        value={navId}
        onchange={(event) => choose(event.currentTarget.value)}
      >
        {#each groups as group (group.label)}
          <optgroup label={group.label}>
            {#each group.sections as section (section.id)}
              <option value={section.id}
                >{section.label}{section.id === 'extension-directory' &&
                configurationDirty
                  ? ' · unsaved changes'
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
      {#if navId === 'extension-directory' && selected !== navId}
        <button class="back" onclick={() => choose('extension-directory')}
          >‹ extensions</button
        >
      {/if}
      <SettingsHeading
        title={current.label}
        scope={selected === 'appearance' ? 'browser + daemon' : group.scope}
        description={extension ? undefined : current.description}
      />
      {#if inventoryError}<p role="status">
          {inventoryError} <button onclick={refreshPanes}>retry</button>
        </p>{/if}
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
      {#if selected === 'extension-directory'}
        <div class="directory">
          {#if contributed.length}
            <input
              type="search"
              aria-label="find an extension"
              placeholder="find an extension"
              bind:value={query}
            />
          {/if}
          <div class="directory-tools">
            {#each extensionTools as action (action.id)}
              <button onclick={() => choose(action.id)}>{action.label}</button>
            {/each}
          </div>
          <div class="destinations">
            {#each matches as pane (pane.id)}
              <button onclick={() => choose(pane.id)}>
                {pane.label}
              </button>
            {:else}
              {#if query}<p>
                  No matching extensions.
                </p>{:else if !inventoryReady}<p>Loading…</p>{/if}
            {/each}
          </div>
        </div>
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
            ondefaults={refreshPanes}
            configure={configureExtension}
            below={sessionPicker}
          />
        </section>
      {/if}
      {#if visited.includes('accounts')}
        <section hidden={selected !== 'accounts'} aria-label="providers">
          <AccountsSettings active={selected === 'accounts'} />
        </section>
      {/if}
      {#each contributed as pane (pane.id)}
        {#if visited.includes(pane.id)}
          <section hidden={selected !== pane.id} aria-label={pane.label}>
            {#if pane.hasAccount && pane.owner && auth}
              <ToolSignIns owner={pane.owner} {auth} onrefresh={refreshPanes} />
            {/if}
            {#if pane.screen}<pane.screen
                active={selected === pane.id}
                onopen={choose}
              />{/if}
          </section>
        {/if}
      {/each}
      {#if editorOpened}
        <section hidden={!showFields} aria-label="Extension settings">
          <ConfigurationSettings
            owner={extension?.owner}
            ondirty={(value) => (configurationDirty = value)}
            onbusy={(value) => (configurationSaving = value)}
          />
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
    grid-template: minmax(0, 1fr) / 200px minmax(0, 1fr);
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
    padding: 22px 10px;
    gap: 18px;
    background: var(--rail);
    overflow-y: auto;
  }
  .back {
    padding: 0;
    margin-bottom: 10px;
    color: var(--muted);
    background: transparent;
  }
  .back:hover {
    color: var(--text);
  }
  .directory {
    display: grid;
    gap: 12px;
  }
  .directory input {
    padding: 7px 10px;
    min-width: 0;
    font: inherit;
    color: inherit;
    border-radius: 6px;
    border: 1px solid var(--selected);
    background: var(--field);
  }
  .destinations button {
    display: flex;
    width: 100%;
    gap: 8px;
    align-items: center;
    padding: 9px 4px;
    border-bottom: 1px solid var(--selected);
    background: none;
    text-align: left;
  }
  .destinations button:hover,
  .directory-tools button:hover {
    color: var(--accent);
  }
  .directory-tools {
    display: flex;
    flex-wrap: wrap;
    gap: 18px;
  }
  .directory-tools button {
    background: none;
    padding: 5px 0;
    color: var(--muted);
  }
  .section-picker {
    display: none;
  }
  nav button {
    display: flex;
    align-items: center;
    gap: 8px;
    width: 100%;
    padding: 8px 10px;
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
    padding-bottom: 0;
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
  }
</style>
