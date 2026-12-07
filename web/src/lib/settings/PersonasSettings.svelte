<script lang="ts">
  import { onMount } from 'svelte';
  import {
    archivePersona,
    exportPersona,
    importPersona,
    personaWithEtag,
    personas,
    previewPersona,
    reloadPersonas,
    savePersona,
    type Persona,
    type PersonaCompaction,
    type PersonaDetail,
  } from '../api';
  import ModelChoice from '../ModelChoice.svelte';

  let { oncatalogchange = () => {} }: { oncatalogchange?: () => void } =
    $props();

  let items = $state<Persona[]>([]);
  let selected = $state<PersonaDetail | null>(null);
  let selectedEtag = $state('');
  let path = $state('');
  let workspace = $state('');
  let editorWorkspace = $state('');
  let loading = $state(true);
  let busy = $state(false);
  let inspecting = $state(false);
  let error = $state('');
  let reloadReport = $state<string[]>([]);
  let discovery = 0;
  let profile = $state<string | null>(null);
  let model = $state<string | null>(null);
  let effort = $state<string | null>('inherit');
  let hasEffortDefault = $state(false);
  let effortMode = $state<'inherit' | 'default' | 'specific'>('inherit');
  let cyberAccess = $state<string | null>(null);
  let choosingModel = $state(false);
  let id = $state('');
  let name = $state('');
  let description = $state('');
  let body = $state('');
  let includes = $state('');
  let compactionMode = $state<'' | PersonaCompaction['mode']>('');
  let compactionInstructions = $state('');
  let compactionBytes = $derived(
    new TextEncoder().encode(compactionInstructions).length,
  );
  let editing = $state(false);
  let previewText = $state('');
  let previewLoading = $state(false);
  let previewGeneration = 0;

  $effect(() => {
    editing;
    id;
    editorWorkspace;
    selectedEtag;
    body;
    includes;
    compactionMode;
    compactionInstructions;
    name;
    description;
    profile;
    model;
    effort;
    hasEffortDefault;
    effortMode;
    previewGeneration++;
    previewText = '';
    previewLoading = false;
  });

  async function refresh(scope = workspace.trim()) {
    const generation = ++discovery;
    loading = true;
    inspecting = false;
    error = '';
    selected = null;
    selectedEtag = '';
    items = [];
    try {
      const found = await personas(scope);
      if (generation === discovery) items = found;
    } catch (cause) {
      if (generation === discovery) error = String(cause);
    } finally {
      if (generation === discovery) loading = false;
    }
  }

  onMount(() => void refresh());

  function modeFor(
    effort: string | null | undefined,
  ): 'inherit' | 'default' | 'specific' {
    if (effort === 'default') return 'default';
    return effort && effort !== 'inherit' ? 'specific' : 'inherit';
  }

  function beginNew(copy?: PersonaDetail) {
    discovery++;
    inspecting = false;
    error = '';
    selected = copy ?? null;
    editorWorkspace = workspace.trim();
    selectedEtag = '';
    editing = true;
    id = copy ? `${copy.id}-copy` : '';
    name = copy ? `${copy.name} copy` : '';
    description = copy?.description ?? '';
    // A copy must not depend on includes relative to the original import source.
    body = copy?.instructions ?? '';
    includes = '';
    compactionMode = copy?.compaction?.mode ?? '';
    compactionInstructions = copy?.compaction?.instructions ?? '';
    profile = copy?.model?.split('/')[0] ?? null;
    model = copy?.model?.split('/').slice(1).join('/') ?? null;
    effort = copy?.effort ?? 'inherit';
    hasEffortDefault = copy?.effort != null;
    effortMode = modeFor(copy?.effort);
    cyberAccess = null;
    choosingModel = !!copy?.model;
  }

  async function inspect(item: Persona): Promise<PersonaDetail | null> {
    const generation = ++discovery;
    inspecting = true;
    editing = false;
    selected = null;
    selectedEtag = '';
    error = '';
    try {
      const result = await personaWithEtag(item.workspace, item.id);
      if (generation !== discovery) return null;
      selected = result.value;
      editorWorkspace = result.value.workspace;
      selectedEtag = result.etag;
      id = result.value.id;
      name = result.value.name;
      description = result.value.description;
      body = result.value.body ?? result.value.instructions;
      includes = result.value.includes.join('\n');
      compactionMode = result.value.compaction?.mode ?? '';
      compactionInstructions = result.value.compaction?.instructions ?? '';
      profile = result.value.model?.split('/')[0] ?? null;
      model = result.value.model?.split('/').slice(1).join('/') ?? null;
      effort = result.value.effort ?? 'inherit';
      hasEffortDefault = result.value.effort != null;
      effortMode = modeFor(result.value.effort);
      cyberAccess = null;
      choosingModel = !!result.value.model;
      return result.value;
    } catch (cause) {
      if (generation === discovery) await report(cause);
      return null;
    } finally {
      if (generation === discovery) inspecting = false;
    }
  }

  function draft() {
    return {
      name: name.trim(),
      description: description.trim(),
      model: choosingModel && profile && model ? `${profile}/${model}` : null,
      effort: hasEffortDefault
        ? effortMode === 'specific'
          ? effort
          : effortMode
        : null,
      body,
      includes: includes
        .split('\n')
        .map((line) => line.trim())
        .filter(Boolean),
      compaction: compactionMode
        ? { mode: compactionMode, instructions: compactionInstructions }
        : null,
    };
  }

  function compactionPolicyError(): string {
    if (!compactionMode) return '';
    if (!compactionInstructions.trim())
      return 'Compaction instructions cannot be blank.';
    if (compactionBytes > 32768)
      return 'Compaction instructions must be at most 32,768 UTF-8 bytes.';
    return '';
  }

  async function preview() {
    const policyError = compactionPolicyError();
    if (policyError) {
      error = policyError;
      return;
    }
    const key = selectedEtag ? selected?.id : id.trim();
    if (!key || previewLoading) return;
    const generation = previewGeneration;
    previewLoading = true;
    error = '';
    try {
      const result = await previewPersona(
        editorWorkspace,
        key,
        draft(),
        selectedEtag || undefined,
      );
      if (generation === previewGeneration) previewText = result.instructions;
    } catch (cause) {
      if (generation === previewGeneration) error = String(cause);
    } finally {
      if (generation === previewGeneration) previewLoading = false;
    }
  }

  async function save() {
    if (busy || !editing) return;
    const policyError = compactionPolicyError();
    if (policyError) {
      error = policyError;
      return;
    }
    const key = selectedEtag ? selected?.id : id.trim();
    if (!key) {
      error = 'Enter a persona ID.';
      return;
    }
    busy = true;
    error = '';
    try {
      const saved = await savePersona(
        editorWorkspace,
        key,
        draft(),
        selectedEtag || undefined,
      );
      oncatalogchange();
      editing = false;
      await refresh();
      await inspect(saved);
    } catch (cause) {
      await report(cause);
    } finally {
      busy = false;
    }
  }

  async function importFile() {
    if (busy || loading || inspecting || editing || !path.trim()) return;
    busy = true;
    error = '';
    try {
      const filename = path.trim().replace(/\\/g, '/').split('/').pop() ?? '';
      const id = filename.replace(/\.md$/i, '');
      const existing = items.find(
        (item) => item.id === id && item.workspace === workspace.trim(),
      );
      if (
        existing &&
        (!selected ||
          selected.id !== id ||
          selected.workspace !== workspace.trim())
      )
        throw new Error(
          'Inspect this persona before replacing its saved revision.',
        );
      await importPersona(
        workspace.trim(),
        path.trim(),
        existing ? selectedEtag : undefined,
      );
      oncatalogchange();
      path = '';
      await refresh();
    } catch (cause) {
      await report(cause);
    } finally {
      busy = false;
    }
  }

  async function duplicate(item: Persona) {
    const copy = await inspect(item);
    if (copy) beginNew(copy);
  }

  async function archive(item: Persona) {
    if (
      !selected ||
      selected.id !== item.id ||
      selected.workspace !== item.workspace
    )
      return;
    if (
      !confirm(
        `Archive “${selected.name}”? Existing sessions keep their pinned version.`,
      )
    )
      return;
    busy = true;
    error = '';
    try {
      await archivePersona(item.workspace, item.id, selectedEtag);
      oncatalogchange();
      selected = null;
      selectedEtag = '';
      await refresh();
    } catch (cause) {
      await report(cause);
    } finally {
      busy = false;
    }
  }

  async function reload() {
    if (busy) return;
    busy = true;
    error = '';
    reloadReport = [];
    try {
      const result = await reloadPersonas(workspace.trim());
      oncatalogchange();
      reloadReport = [
        `${result.imported.length} imported`,
        `${result.unchanged.length} unchanged`,
        ...result.conflicts.map(
          (item) =>
            `Conflict ${item.workspace || 'global'}/${item.id}: ${item.message}`,
        ),
        ...result.errors.map((item) => `Skipped ${item.path}: ${item.message}`),
      ];
      await refresh();
    } catch (cause) {
      await report(cause);
    } finally {
      busy = false;
    }
  }

  async function report(cause: unknown) {
    const message = String(cause);
    if ((cause as { status?: number }).status === 412) {
      try {
        items = await personas(workspace.trim());
      } catch {
        // Keep the observed revision and draft available for a deliberate retry.
      }
    }
    error = message;
  }

  async function download(item: Persona) {
    try {
      const data = await exportPersona(item.workspace, item.id);
      const link = document.createElement('a');
      link.href = URL.createObjectURL(
        new Blob([data.content], { type: 'text/markdown' }),
      );
      link.download = data.filename;
      link.click();
      setTimeout(() => URL.revokeObjectURL(link.href), 0);
    } catch (cause) {
      await report(cause);
    }
  }
</script>

<section class="personas" aria-label="Personas">
  <p>
    Personas are saved in the catalog, not written back to source files. Project
    scope shadows global entries with the same ID.
  </p>
  <label>
    <span>Workspace scope</span>
    <input
      bind:value={workspace}
      placeholder="/path/to/project (blank for global)"
      onchange={(event) => {
        workspace = event.currentTarget.value;
        reloadReport = [];
        void refresh(event.currentTarget.value.trim());
      }}
      disabled={busy || editing}
    />
  </label>
  <div class="actions">
    <button
      class="primary"
      onclick={() => beginNew()}
      disabled={busy || editing || loading}
    >
      New persona
    </button>
    <button onclick={() => reload()} disabled={busy || editing}>
      Reload files…
    </button>
  </div>
  <form
    onsubmit={(event) => {
      event.preventDefault();
      void importFile();
    }}
  >
    <label>
      <span>Import a file path</span>
      <input
        bind:value={path}
        placeholder="/home/you/.albedo/personas/researcher.md"
        disabled={busy || loading || inspecting || editing}
      />
    </label>
    <button disabled={busy || loading || inspecting || editing || !path.trim()}>
      Import
    </button>
  </form>
  {#if error}<p class="error" role="alert">{error}</p>{/if}
  {#if reloadReport.length}<aside aria-label="Reload results">
      <strong>Reload results</strong>
      <ul>
        {#each reloadReport as line}<li>{line}</li>{/each}
      </ul>
    </aside>{/if}
  {#if loading}<p class="muted" role="status">
      Loading personas…
    </p>{:else if !items.length}<p class="muted">
      No personas in this scope.
    </p>{/if}
  <ul class="list">
    {#each items as item (`${item.workspace}/${item.id}`)}
      <li>
        <button
          class="name"
          disabled={busy || editing}
          onclick={() => void inspect(item)}
        >
          {item.name}
        </button>
        <span>{item.workspace || 'global'} · {item.id} · r{item.revision}</span>
        <button onclick={() => void download(item)} disabled={busy}>
          Export
        </button>
        <button
          onclick={() => void duplicate(item)}
          disabled={busy || editing}
          title="Create a standalone copy of the saved instructions"
        >
          Duplicate
        </button>
        <button
          class="danger"
          onclick={() => void archive(item)}
          disabled={busy ||
            editing ||
            selected?.id !== item.id ||
            selected?.workspace !== item.workspace}
        >
          Archive
        </button>
      </li>
    {/each}
  </ul>
  {#if inspecting}<p class="muted" role="status">Loading persona…</p>{/if}
  {#if selected && !editing}
    <article>
      <h3>{selected.name}</h3>
      <p>
        {selected.description || 'No description'} · {selected.workspace ||
          'global'} · revision {selected.revision}
      </p>
      <pre>{selected.instructions}</pre>
      <button
        onclick={async () => {
          if (selected && (await inspect(selected))) editing = true;
        }}
      >
        Edit
      </button>
    </article>
  {/if}
  {#if editing}
    <article class="editor">
      <h3>
        {selectedEtag && selected
          ? `Edit ${selected.name}`
          : selected
            ? `Duplicate ${selected.name}`
            : 'New persona'}
      </h3>
      <p class="muted">Saving in {editorWorkspace || 'global'} scope</p>
      <label>
        <span>ID</span><input
          bind:value={id}
          disabled={busy || !!selectedEtag}
          placeholder="researcher"
        />
      </label>
      <label>
        <span>Name</span><input bind:value={name} disabled={busy} />
      </label>
      <label>
        <span>Description</span><input
          bind:value={description}
          disabled={busy}
        />
      </label>
      <label>
        <span>Main agent instructions</span><textarea
          bind:value={body}
          rows="9"
          disabled={busy}></textarea>
      </label>
      <h4>Compaction policy</h4>
      <p class="muted">
        This is separate from the main agent instructions and only applies when
        history is summarized or merged. Notes and rewind summaries are
        unchanged; snapcompact still uses its normal frame path.
      </p>
      <label>
        <span>Policy mode</span>
        <select bind:value={compactionMode} disabled={busy}>
          <option value="">Built-in</option>
          <option value="augment">Additional instructions</option>
          <option value="replace_system">Custom system prompt</option>
        </select>
      </label>
      {#if compactionMode === 'augment'}
        <p class="muted">
          These instructions are added to the compaction strategy's built-in
          prompt.
        </p>
      {/if}
      {#if compactionMode}
        <label>
          <span>
            {compactionMode === 'augment'
              ? 'Additional instructions'
              : 'Custom system prompt'}
          </span>
          <textarea bind:value={compactionInstructions} rows="6" disabled={busy}
          ></textarea>
          <span>{compactionBytes} / 32,768 UTF-8 bytes</span>
        </label>
        {#if compactionMode === 'replace_system'}
          <p class="muted">
            This fully replaces the strategy's system prompt with a standalone
            request. It can cost more because it cannot reuse the main-agent
            request cache.
          </p>
        {/if}
      {/if}
      <label>
        <span>
          Include files (relative Markdown paths, one per line)
        </span><textarea bind:value={includes} rows="3" disabled={busy}
        ></textarea>
      </label>
      <h4>Default model and reasoning</h4>
      <label class="check">
        <input type="checkbox" bind:checked={choosingModel} disabled={busy} />
        Set a model default
      </label>
      <label class="check">
        <input
          type="checkbox"
          bind:checked={hasEffortDefault}
          disabled={busy}
        />
        Set a reasoning default
      </label>
      {#if hasEffortDefault}
        <label>
          <span>Reasoning mode</span>
          <select bind:value={effortMode} disabled={busy}>
            <option value="inherit">Follow profile</option>
            <option value="default">Model default</option>
            <option value="specific">Specific supported level</option>
          </select>
        </label>
      {/if}
      {#if choosingModel || (hasEffortDefault && effortMode === 'specific')}
        <ModelChoice
          bind:profile
          bind:model
          bind:effort
          bind:cyberAccess
          showReasoning={hasEffortDefault && effortMode === 'specific'}
          allowBlue={false}
        />
      {/if}
      <h4>Persona instructions preview</h4>
      <button
        type="button"
        onclick={() => void preview()}
        disabled={busy || previewLoading}
      >
        {previewLoading ? 'Composing…' : 'Preview composed instructions'}
      </button>
      {#if previewText}<pre>{previewText}</pre>{:else}<p class="muted">
          Resolves included files into the main persona instructions. This is
          not the runtime-composed strategy prompt.
        </p>{/if}
      <p class="muted">
        Saving changes the catalog only. Source files are never edited.
      </p>
      <div class="actions">
        <button class="primary" onclick={() => void save()} disabled={busy}>
          Save revision
        </button>
        <button
          disabled={busy}
          onclick={() => {
            editing = false;
          }}
        >
          Cancel
        </button>
      </div>
    </article>
  {/if}
</section>

<style>
  .personas {
    display: flex;
    flex-direction: column;
    gap: 14px;
    max-width: 760px;
    min-width: 0;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  p {
    margin: 0;
    color: var(--muted);
    line-height: 1.5;
  }
  h3,
  h4 {
    margin: 0;
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  h3 {
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  form,
  .actions,
  li {
    display: flex;
    align-items: end;
    gap: 8px;
    flex-wrap: wrap;
  }
  form > label {
    flex: 1 1 240px;
  }
  label {
    min-width: 0;
    display: grid;
    gap: 4px;
  }
  label > span,
  .check {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  button,
  input,
  textarea,
  select {
    min-width: 0;
    padding: 5px 10px;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    font: inherit;
  }
  input:disabled,
  textarea:disabled,
  select:disabled {
    color: var(--muted);
    background: var(--well);
  }
  input::placeholder,
  textarea::placeholder {
    color: var(--faint);
  }
  textarea {
    resize: vertical;
  }
  button {
    cursor: pointer;
  }
  button:disabled {
    opacity: 0.45;
    cursor: default;
  }
  button:focus-visible,
  input:focus-visible,
  textarea:focus-visible,
  select:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .primary {
    background: var(--accent);
    border-color: var(--accent);
    color: var(--surface);
  }
  .danger {
    color: var(--danger);
    border-color: var(--danger);
  }
  .list {
    list-style: none;
    padding: 0;
    margin: 0;
  }
  li {
    align-items: center;
    padding: 12px 0;
    border-bottom: 1px solid var(--selected);
  }
  li .name {
    font-weight: var(--weight-strong);
  }
  li span {
    min-width: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
    flex: 1;
  }
  article {
    display: flex;
    flex-direction: column;
    gap: 12px;
    min-width: 0;
    padding: 16px;
    border: 1px solid var(--selected);
    border-radius: 10px;
  }
  article > button {
    align-self: flex-start;
  }
  pre,
  aside {
    margin: 0;
    max-height: 280px;
    overflow: auto;
    padding: 12px;
    background: var(--field);
    border-radius: 8px;
    overflow-wrap: anywhere;
  }
  pre {
    white-space: pre-wrap;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .error {
    color: var(--danger);
  }
  .muted {
    color: var(--muted);
  }
  .check {
    display: flex;
    align-items: center;
    gap: 6px;
  }
  .check input {
    flex: none;
    margin: 0;
    padding: 0;
    accent-color: var(--accent);
  }
  @media (max-width: 760px) {
    input,
    textarea,
    select {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale)));
    }
  }
  @media (max-width: 600px) {
    li {
      align-items: flex-start;
    }
    li span {
      flex-basis: 100%;
      order: 2;
    }
  }
</style>
