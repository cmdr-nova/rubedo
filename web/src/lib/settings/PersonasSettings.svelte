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
  import Button from '../ui/parts/Button.svelte';
  import Checkbox from '../ui/parts/Checkbox.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Select from '../ui/parts/Select.svelte';
  import Textarea from '../ui/parts/Textarea.svelte';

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
  <div class="short">
    <Field label="Workspace scope" help="blank for global">
      {#snippet control({ id, describedby })}
        <Input
          {id}
          aria-describedby={describedby}
          mono
          bind:value={workspace}
          placeholder="/path/to/project"
          onchange={(event) => {
            workspace = event.currentTarget.value;
            reloadReport = [];
            void refresh(event.currentTarget.value.trim());
          }}
          disabled={busy || editing}
        />
      {/snippet}
    </Field>
  </div>
  <div class="actions">
    <Button
      variant="primary"
      icon="plus"
      onclick={() => beginNew()}
      disabled={busy || editing || loading}
    >
      New persona
    </Button>
    <Button
      icon="refresh-cw"
      onclick={() => reload()}
      disabled={busy || editing}
    >
      Reload files…
    </Button>
  </div>
  <form
    class="import"
    onsubmit={(event) => {
      event.preventDefault();
      void importFile();
    }}
  >
    <div class="path">
      <Field label="Import a file path">
        {#snippet control({ id })}
          <Input
            {id}
            mono
            bind:value={path}
            placeholder="/home/you/.albedo/personas/researcher.md"
            disabled={busy || loading || inspecting || editing}
          />
        {/snippet}
      </Field>
    </div>
    <Button
      type="submit"
      disabled={busy || loading || inspecting || editing || !path.trim()}
    >
      Import
    </Button>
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
  {#if items.length}
    <ul class="list">
      {#each items as item (`${item.workspace}/${item.id}`)}
        <li>
          <button
            class="name"
            disabled={busy || editing}
            aria-current={selected?.id === item.id &&
            selected?.workspace === item.workspace
              ? 'true'
              : undefined}
            onclick={() => void inspect(item)}
          >
            <span class="title">{item.name}</span>
            <span class="desc">
              {item.workspace || 'global'} · {item.id} · r{item.revision}
            </span>
          </button>
          <div class="row-actions">
            <Button
              variant="ghost"
              size="sm"
              onclick={() => void download(item)}
              disabled={busy}
            >
              Export
            </Button>
            <Button
              variant="ghost"
              size="sm"
              onclick={() => void duplicate(item)}
              disabled={busy || editing}
              title="Create a standalone copy of the saved instructions"
            >
              Duplicate
            </Button>
            <Button
              variant="ghost"
              size="sm"
              onclick={() => void archive(item)}
              disabled={busy ||
                editing ||
                selected?.id !== item.id ||
                selected?.workspace !== item.workspace}
            >
              Archive
            </Button>
          </div>
        </li>
      {/each}
    </ul>
  {/if}
  {#if inspecting}<p class="muted" role="status">Loading persona…</p>{/if}
  {#if selected && !editing}
    <article class="card">
      <header>
        <div>
          <h3>{selected.name}</h3>
          <p>
            {selected.description || 'No description'} · {selected.workspace ||
              'global'} · revision {selected.revision}
          </p>
        </div>
        <Button
          icon="pencil"
          onclick={async () => {
            if (selected && (await inspect(selected))) editing = true;
          }}
        >
          Edit
        </Button>
      </header>
      <pre>{selected.instructions}</pre>
    </article>
  {/if}
  {#if editing}
    <div class="editor">
      <div>
        <h3>
          {selectedEtag && selected
            ? `Edit ${selected.name}`
            : selected
              ? `Duplicate ${selected.name}`
              : 'New persona'}
        </h3>
        <p class="muted">Saving in {editorWorkspace || 'global'} scope</p>
      </div>
      <div class="short">
        <Field label="ID">
          {#snippet control({ id: fieldId })}
            <Input
              id={fieldId}
              mono
              bind:value={id}
              disabled={busy || !!selectedEtag}
              placeholder="researcher"
            />
          {/snippet}
        </Field>
      </div>
      <div class="short">
        <Field label="Name">
          {#snippet control({ id: fieldId })}
            <Input id={fieldId} bind:value={name} disabled={busy} />
          {/snippet}
        </Field>
      </div>
      <div class="short">
        <Field label="Description">
          {#snippet control({ id: fieldId })}
            <Input id={fieldId} bind:value={description} disabled={busy} />
          {/snippet}
        </Field>
      </div>
      <Field label="Main agent instructions">
        {#snippet control({ id: fieldId })}
          <Textarea
            id={fieldId}
            mono
            bind:value={body}
            rows={9}
            disabled={busy}
          />
        {/snippet}
      </Field>
      <hr />
      <div>
        <h4>Compaction policy</h4>
        <p class="muted">
          This is separate from the main agent instructions and only applies
          when history is summarized or merged. Notes and rewind summaries are
          unchanged; snapcompact still uses its normal frame path.
        </p>
      </div>
      <div class="short">
        <Field
          label="Policy mode"
          help={compactionMode === 'augment'
            ? "These instructions are added to the compaction strategy's built-in prompt."
            : ''}
        >
          {#snippet control({ id: fieldId, describedby })}
            <Select
              id={fieldId}
              aria-describedby={describedby}
              bind:value={compactionMode}
              disabled={busy}
            >
              <option value="">Built-in</option>
              <option value="augment">Additional instructions</option>
              <option value="replace_system">Custom system prompt</option>
            </Select>
          {/snippet}
        </Field>
      </div>
      {#if compactionMode}
        <Field
          label={compactionMode === 'augment'
            ? 'Additional instructions'
            : 'Custom system prompt'}
          help="{compactionBytes} / 32,768 UTF-8 bytes"
        >
          {#snippet control({ id: fieldId, describedby })}
            <Textarea
              id={fieldId}
              aria-describedby={describedby}
              mono
              bind:value={compactionInstructions}
              rows={6}
              disabled={busy}
            />
          {/snippet}
        </Field>
        {#if compactionMode === 'replace_system'}
          <p class="muted">
            This fully replaces the strategy's system prompt with a standalone
            request. It can cost more because it cannot reuse the main-agent
            request cache.
          </p>
        {/if}
      {/if}
      <Field label="Include files" help="relative Markdown paths, one per line">
        {#snippet control({ id: fieldId, describedby })}
          <Textarea
            id={fieldId}
            aria-describedby={describedby}
            mono
            bind:value={includes}
            rows={3}
            disabled={busy}
          />
        {/snippet}
      </Field>
      <hr />
      <h4>Default model and reasoning</h4>
      <div class="checks">
        <Checkbox bind:checked={choosingModel} disabled={busy}>
          Set a model default
        </Checkbox>
        <Checkbox bind:checked={hasEffortDefault} disabled={busy}>
          Set a reasoning default
        </Checkbox>
      </div>
      {#if hasEffortDefault}
        <div class="short">
          <Field label="Reasoning mode">
            {#snippet control({ id: fieldId })}
              <Select id={fieldId} bind:value={effortMode} disabled={busy}>
                <option value="inherit">Follow profile</option>
                <option value="default">Model default</option>
                <option value="specific">Specific supported level</option>
              </Select>
            {/snippet}
          </Field>
        </div>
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
      <hr />
      <h4>Persona instructions preview</h4>
      <div>
        <Button
          busy={previewLoading}
          onclick={() => void preview()}
          disabled={busy || previewLoading}
        >
          Preview composed instructions
        </Button>
      </div>
      {#if previewText}<pre>{previewText}</pre>{:else}<p class="muted">
          Resolves included files into the main persona instructions. This is
          not the runtime-composed strategy prompt.
        </p>{/if}
      <p class="muted">
        Saving changes the catalog only. Source files are never edited.
      </p>
      <div class="actions">
        <Button variant="primary" onclick={() => void save()} disabled={busy}>
          Save revision
        </Button>
        <Button
          variant="ghost"
          disabled={busy}
          onclick={() => {
            editing = false;
          }}
        >
          Cancel
        </Button>
      </div>
    </div>
  {/if}
</section>

<style>
  .personas,
  .editor {
    display: flex;
    flex-direction: column;
    gap: 22px;
    max-width: 640px;
    min-width: 0;
    color: var(--text);
  }
  p {
    margin: 0;
    color: var(--muted);
    line-height: 1.5;
  }
  h3,
  h4 {
    margin: 0;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  h4 {
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .editor > h4 {
    margin-bottom: calc(-1 * var(--space-4));
  }
  h4 + p {
    margin-top: var(--space-1);
  }
  hr {
    width: 100%;
    height: 1px;
    margin: 0;
    background: var(--line);
    border: 0;
  }
  .short {
    max-width: 320px;
  }
  .actions,
  .checks {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
  }
  .checks {
    flex-direction: column;
  }
  .import {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: var(--space-4);
  }
  .path {
    flex: 0 1 320px;
    min-width: 0;
  }
  /* Personas are rows: the name and its facts, actions at the end. */
  .list {
    display: grid;
    gap: 1px;
    margin: 0 calc(-1 * var(--space-4));
    padding: 0;
    list-style: none;
  }
  .list li {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-2) var(--space-4);
    padding-inline-end: var(--space-2);
    border-radius: var(--r-md);
  }
  .list li:hover {
    background: var(--hover);
  }
  .name {
    display: grid;
    flex: 1 1 240px;
    min-width: 0;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
  }
  .name:focus-visible {
    outline-offset: -2px;
  }
  .name:disabled {
    cursor: default;
  }
  .name[aria-current='true'] {
    background: var(--accent-soft);
  }
  .name[aria-current='true'] .title {
    color: var(--accent);
  }
  .title {
    font-weight: var(--weight-medium);
  }
  .desc {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }
  .row-actions {
    display: flex;
    gap: var(--space-2);
  }
  .card {
    display: grid;
    gap: var(--space-4);
    min-width: 0;
    padding: var(--space-6);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .card > header {
    display: flex;
    align-items: flex-start;
    gap: var(--space-5);
  }
  .card > header > div {
    flex: 1;
    min-width: 0;
  }
  .card > header p {
    margin-top: 2px;
  }
  pre,
  aside {
    max-height: 280px;
    margin: 0;
    padding: var(--space-5);
    overflow: auto;
    overflow-wrap: anywhere;
    background: var(--well);
    border-radius: var(--r-md);
    box-shadow: var(--sunk);
  }
  pre {
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: pre-wrap;
  }
  aside ul {
    margin: var(--space-3) 0 0;
    padding-inline-start: var(--space-7);
  }
  .error {
    color: var(--danger);
  }
</style>
