<script lang="ts">
  import SettingsPanel from './SettingsPanel.svelte';
  import { effectiveBoolean } from './configuration.js';
  import SettingsPane from './SettingsPane.svelte';
  import { onMount } from 'svelte';
  import {
    ApiError,
    patchSettingsGroup,
    readSettingsGroup,
    type DeclaredSetting,
    type DeclaredSettings,
    type DeclaredSettingsPatch,
    type DeclaredSettingsSection,
  } from '../api';

  // The sections extensions and the daemon declare, edited as text. An empty
  // field means the default applies. The daemon owns validation; a 412 keeps
  // the draft until the person chooses to discard it and read again.
  let {
    owner,
    ondirty,
    onbusy,
  }: {
    owner?: string;
    ondirty?: (dirty: boolean) => void;
    onbusy?: (busy: boolean) => void;
  } = $props();

  const CATEGORIES: Record<DeclaredSettingsSection['category'], string> = {
    web_search: 'web search',
    context: 'context',
    agents: 'agents',
    models_and_caching: 'models and caching',
    tools: 'tools',
  };
  const ORDER = Object.keys(
    CATEGORIES,
  ) as DeclaredSettingsSection['category'][];
  let base = $state<{ etag: string; value: DeclaredSettings } | null>(null);
  let loadError = $state('');
  let drafts = $state<Record<string, string>>({});
  let booleanDrafts = $state<Record<string, boolean | null>>({});
  let pairDrafts = $state<Record<string, Pair[]>>({});
  let saving = $state(false);
  $effect(() => onbusy?.(saving));
  let saveError = $state('');
  let stale = $state(false);
  let notice = $state<string[]>([]);
  let savedOnce = $state(false);
  let loading = $state(false);
  let filter = $state('');
  let activeField = $state('');

  const id = (section: DeclaredSettingsSection, field: DeclaredSetting) =>
    `${section.name}\u0000${field.key}`;
  const saved = (field: DeclaredSetting) =>
    field.value === null ? '' : String(field.value);
  type Pair = { name: string; value: string };
  const PARTS = ['name', 'value'] as const;
  type Value = DeclaredSettingsPatch['values'][string][string];
  const savedPairs = (field: DeclaredSetting): Pair[] =>
    field.value !== null && typeof field.value === 'object'
      ? Object.entries(field.value).map(([name, value]) => ({ name, value }))
      : [];
  // Filtering only chooses what is shown; edits live in `drafts` and `entries` ignores it.
  const groups = $derived.by(() => {
    const needle = (owner ? '' : filter.trim()).toLowerCase();
    const has = (...texts: string[]) =>
      texts.some((text) => text.toLowerCase().includes(needle));
    const shown: {
      category: DeclaredSettingsSection['category'];
      sections: DeclaredSettingsSection[];
    }[] = [];
    for (const category of ORDER) {
      const inCategory = (base?.value.sections ?? []).filter(
        (section) =>
          section.category === category && (!owner || section.name === owner),
      );
      const sections: DeclaredSettingsSection[] = [];
      for (const section of inCategory) {
        if (
          !needle ||
          has(
            category,
            CATEGORIES[category],
            section.label,
            section.name,
            section.description,
          )
        ) {
          sections.push(section);
          continue;
        }
        const fields = section.fields.filter((field) =>
          has(field.label, field.key, field.description),
        );
        if (fields.length) sections.push({ ...section, fields });
      }
      if (sections.length) shown.push({ category, sections });
    }
    return shown;
  });

  function parse(
    field: DeclaredSetting,
    text: string,
  ): number | string | null | undefined {
    const trimmed = text.trim();
    if (!trimmed) return null;
    if (field.kind === 'text') return text;
    if (!/^-?\d+$/.test(trimmed)) return undefined;
    const number = Number(trimmed);
    return Number.isSafeInteger(number) ? number : undefined;
  }

  // The daemon checks the limits; this only keeps a row from saving as
  // something other than what it shows. Rows with neither part are ignored.
  function pairProblem(rows: Pair[]): { row: number; text: string } | null {
    const names = new Set<string>();
    for (const [row, { name, value }] of rows.entries()) {
      const text = !name
        ? value.trim() && 'every value needs a name'
        : /[\s=]/.test(name)
          ? `“${name}” cannot hold spaces or “=”`
          : names.has(name)
            ? `“${name}” appears twice`
            : !value.trim() && `“${name}” needs a value`;
      if (text) return { row, text };
      names.add(name);
    }
    return null;
  }

  function pairObject(rows: Pair[]): Record<string, string> | null {
    const filled = rows.filter((row) => row.name);
    return filled.length
      ? Object.fromEntries(filled.map((row) => [row.name, row.value]))
      : null;
  }

  const pairKey = (rows: Pair[]) =>
    JSON.stringify(
      Object.entries(pairObject(rows) ?? {}).sort(([a], [b]) =>
        a < b ? -1 : 1,
      ),
    );

  function editPairs(
    key: string,
    field: DeclaredSetting,
    change: (rows: Pair[]) => Pair[],
  ) {
    pairDrafts[key] = change(pairDrafts[key] ?? savedPairs(field));
  }

  const entries = $derived.by(() => {
    const out: {
      section: DeclaredSettingsSection;
      field: DeclaredSetting;
      value: Value | undefined;
    }[] = [];
    for (const section of base?.value.sections ?? []) {
      for (const field of section.fields) {
        if (field.kind === 'boolean') {
          if (Object.hasOwn(booleanDrafts, id(section, field))) {
            const value = booleanDrafts[id(section, field)];
            if (value !== field.value) out.push({ section, field, value });
          }
          continue;
        }
        if (field.kind === 'map' || field.kind === 'choices') {
          const rows = pairDrafts[id(section, field)];
          if (!rows) continue;
          const value = pairProblem(rows) ? undefined : pairObject(rows);
          if (
            value === undefined ||
            pairKey(rows) !== pairKey(savedPairs(field))
          )
            out.push({ section, field, value });
          continue;
        }
        const text = drafts[id(section, field)] ?? saved(field);
        if (text !== saved(field))
          out.push({ section, field, value: parse(field, text) });
      }
    }
    return out;
  });
  const dirty = $derived(entries.length > 0);
  const otherEdits = $derived(
    !!owner && entries.some((entry) => entry.section.name !== owner),
  );
  const invalid = $derived(entries.some((entry) => entry.value === undefined));
  $effect(() => ondirty?.(dirty));
  $effect(() => {
    if (dirty) {
      savedOnce = false;
      notice = [];
    }
  });

  function adopt(next: { etag: string; value: DeclaredSettings }) {
    base = next;
    drafts = {};
    booleanDrafts = {};
    pairDrafts = {};
  }

  function booleanValue(field: DeclaredSetting, key: string): boolean {
    return effectiveBoolean(
      field.value,
      field.default,
      Object.hasOwn(booleanDrafts, key),
      booleanDrafts[key],
    );
  }

  async function load() {
    if (loading) return;
    loading = true;
    loadError = '';
    stale = false;
    saveError = '';
    notice = [];
    savedOnce = false;
    try {
      adopt(await readSettingsGroup<DeclaredSettings>('extension_settings'));
    } catch (error) {
      loadError = (error as Error).message;
    } finally {
      loading = false;
    }
  }
  onMount(() => {
    void load();
  });

  async function save() {
    if (!base || !dirty || invalid || saving || loading || stale) return;
    saving = true;
    saveError = '';
    notice = [];
    const values: DeclaredSettingsPatch['values'] = Object.create(null);
    for (const entry of entries)
      (values[entry.section.name] ??= Object.create(null))[entry.field.key] =
        entry.value as Value;
    try {
      const result = await patchSettingsGroup<DeclaredSettings>(
        'extension_settings',
        base.etag,
        { values },
      );
      adopt(result);
      notice = result.warnings;
      savedOnce = true;
    } catch (error) {
      if (error instanceof ApiError && error.status === 412) stale = true;
      else saveError = (error as Error).message;
    } finally {
      saving = false;
    }
  }

  function choices(section: DeclaredSettingsSection, field: DeclaredSetting) {
    const from = base?.value.sections
      .find((full) => full.name === section.name)
      ?.fields.find((other) => other.key === field.options_from);
    const names =
      from && pairObject(pairDrafts[id(section, from)] ?? savedPairs(from));
    return [...(field.options ?? []), ...Object.keys(names ?? {})];
  }

  function range(field: DeclaredSetting): string {
    if (field.kind === 'text') return '';
    const bounds =
      field.minimum !== null && field.maximum !== null
        ? `${field.minimum} to ${field.maximum}`
        : '';
    return field.kind === 'limit'
      ? `${bounds}${bounds ? ', or ' : ''}-1 for no limit`
      : bounds;
  }
</script>

<SettingsPane>
  {#if loadError}
    <div class="banner bad" role="alert">
      <p>Could not read settings: {loadError}</p>
      <button onclick={load} disabled={loading}>retry</button>
    </div>
  {:else if !base}
    <p class="muted">Loading…</p>
  {:else}
    {#if stale}
      <div class="banner bad" role="alert">
        <p>
          These settings changed elsewhere since you read them. Your edits are
          kept but not saved.
        </p>
        <button onclick={load} disabled={loading}>
          discard my edits and reload
        </button>
      </div>
    {/if}
    {#if saveError}<div class="banner bad" role="alert">
        <p>{saveError}</p>
      </div>{/if}
    {#each notice as warning}<div class="banner">
        <p>Warning: {warning}</p>
      </div>{/each}
    {#if !owner}<label class="filter">
        <span>filter extension settings</span>
        <input
          type="search"
          bind:value={filter}
          placeholder="section, setting or description"
          spellcheck="false"
        />
      </label>{/if}
    <fieldset disabled={saving || loading}>
      {#each groups as group (group.category)}
        <SettingsPanel
          plain={!!owner}
          summary={owner || filter.trim()
            ? undefined
            : CATEGORIES[group.category]}
        >
          {#if !owner && filter.trim()}<h3>
              {CATEGORIES[group.category]}
            </h3>{/if}

          {#each group.sections as section (section.name)}
            <div class="card" class:scoped={!!owner}>
              {#if !owner}<h4>{section.label}</h4>{/if}
              {#if !owner && section.description}<p class="hint">
                  {section.description}
                </p>{/if}
              {#if section.problem}<div class="banner bad" role="alert">
                  <p>{section.problem}</p>
                </div>{/if}
              {#each section.fields as field (field.key)}
                {@const key = id(section, field)}
                {@const text = drafts[key] ?? saved(field)}
                {#if field.kind === 'boolean'}
                  <div class="boolean">
                    <label>
                      <input
                        type="checkbox"
                        checked={booleanValue(field, key)}
                        aria-describedby={`hint-${encodeURIComponent(section.name)}-${encodeURIComponent(field.key)}`}
                        onchange={(event) =>
                          (booleanDrafts[key] = event.currentTarget.checked)}
                      />
                      <span>{field.label}</span>
                    </label>
                    {#if (Object.hasOwn(booleanDrafts, key) ? booleanDrafts[key] : field.value) !== null}
                      <button
                        class="reset"
                        onclick={() => (booleanDrafts[key] = null)}
                        aria-label={`Reset ${field.label} to its default`}
                        title="Use the default"
                      >
                        reset
                      </button>
                    {/if}
                    <p
                      class="hint"
                      id={`hint-${encodeURIComponent(section.name)}-${encodeURIComponent(field.key)}`}
                    >
                      {field.description} (default {field.default === null
                        ? 'unset'
                        : String(field.default)})
                    </p>
                  </div>
                {:else if field.kind === 'info'}
                  <div>
                    <span class="label">{field.label}</span>
                    <p>{field.value}</p>
                    <p class="hint">{field.description}</p>
                  </div>
                {:else if field.kind === 'map'}
                  {@const rows = pairDrafts[key] ?? savedPairs(field)}
                  {@const problem = pairProblem(rows)}
                  <div class="pairs" role="group" aria-label={field.label}>
                    <span class="label">{field.label}</span>
                    {#each rows as row, index (index)}
                      <div class="pair">
                        {#each PARTS as part}
                          <input
                            value={row[part]}
                            placeholder={part}
                            spellcheck="false"
                            autocomplete="off"
                            aria-label="{field.label} {part}"
                            aria-invalid={problem?.row === index}
                            oninput={(event) => {
                              const text = event.currentTarget.value;
                              editPairs(key, field, (rows) =>
                                rows.with(index, { ...row, [part]: text }),
                              );
                            }}
                          />
                        {/each}
                        <button
                          class="icon"
                          aria-label="Remove {row.name || index + 1}"
                          onclick={() =>
                            editPairs(key, field, (rows) =>
                              rows.toSpliced(index, 1),
                            )}
                        >
                          ✕
                        </button>
                      </div>
                    {:else}
                      <p class="muted">None set.</p>
                    {/each}
                    <button
                      class="link"
                      onclick={() =>
                        editPairs(key, field, (rows) => [
                          ...rows,
                          { name: '', value: '' },
                        ])}
                    >
                      + add an entry
                    </button>
                  </div>
                  <p class="hint">
                    {field.description}{problem ? ` — ${problem.text}` : ''}
                  </p>
                {:else if field.kind === 'choices'}
                  {@const picks =
                    pairObject(pairDrafts[key] ?? savedPairs(field)) ?? {}}
                  {@const known = choices(section, field)}
                  <div class="choices" role="group" aria-label={field.label}>
                    <span class="label">{field.label}</span>
                    {#each field.rows ?? [] as row (row.name)}
                      {@const pick = Object.hasOwn(picks, row.name)
                        ? picks[row.name]
                        : ''}
                      {@const lost = !!pick && !known.includes(pick)}
                      <label>
                        <span>{row.name}</span>
                        <select
                          value={pick}
                          class:unset={!pick}
                          aria-invalid={lost}
                          onchange={(event) => {
                            const value = event.currentTarget.value;
                            editPairs(key, field, (rows) => [
                              ...rows.filter((pair) => pair.name !== row.name),
                              ...(value ? [{ name: row.name, value }] : []),
                            ]);
                          }}
                        >
                          <option value="">{row.unset}</option>
                          {#each lost ? [...known, pick] : known as option}
                            <option>{option}</option>
                          {/each}
                        </select>
                      </label>
                    {/each}
                  </div>
                  <p class="hint">{field.description}</p>
                {:else}
                  <div class="scalar" class:active={activeField === key}>
                    <div class="row">
                      <label>
                        <span>{field.label}</span>
                        <input
                          value={text}
                          inputmode={field.kind === 'text' ||
                          field.kind === 'limit' ||
                          (field.minimum ?? 0) < 0
                            ? 'text'
                            : 'numeric'}
                          placeholder={field.default === null
                            ? ''
                            : String(field.default)}
                          onfocus={() => (activeField = key)}
                          aria-describedby={`hint-${encodeURIComponent(section.name)}-${encodeURIComponent(field.key)}`}
                          spellcheck="false"
                          aria-invalid={parse(field, text) === undefined}
                          oninput={(event) =>
                            (drafts[key] = event.currentTarget.value)}
                        />
                      </label>
                      {#if text !== ''}<button
                          class="reset"
                          onclick={() => (drafts[key] = '')}
                          aria-label={`Reset ${field.label} to its default`}
                          title="Use the default"
                        >
                          reset
                        </button>{/if}
                    </div>
                    <p
                      class="hint"
                      class:invalid={parse(field, text) === undefined}
                      id={`hint-${encodeURIComponent(section.name)}-${encodeURIComponent(field.key)}`}
                    >
                      {field.description}{range(field)
                        ? ` (${range(field)})`
                        : ''}{parse(field, text) === undefined
                        ? ' — enter a whole number within safe range'
                        : ''}
                    </p>
                  </div>
                {/if}
              {/each}
            </div>
          {/each}
        </SettingsPanel>
      {:else}
        {#if filter.trim()}
          <p class="muted">
            No settings match “{filter.trim()}”.
            <button type="button" onclick={() => (filter = '')}>
              clear filter
            </button>
          </p>
        {:else}
          <p class="muted">No settings to show.</p>
        {/if}
      {/each}
    </fieldset>
    {#if dirty || saving}
      <div class="bar">
        <button
          class="primary"
          onclick={save}
          disabled={!dirty || invalid || saving || loading || stale}
        >
          {saving ? 'saving…' : otherEdits ? 'save all changes' : 'save'}
        </button>
        <button
          onclick={() => {
            drafts = {};
            booleanDrafts = {};
            pairDrafts = {};
            notice = [];
          }}
          disabled={!dirty || saving || loading}
        >
          {otherEdits ? 'revert all changes' : 'revert'}
        </button>
      </div>
    {:else if savedOnce && !saveError && !stale}
      <span class="ok" role="status" aria-label="Settings saved">saved</span>
    {/if}
  {/if}
</SettingsPane>

<style>
  .hint,
  .muted {
    color: var(--muted);
    margin: 0;
  }
  .hint {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  fieldset {
    border: 0;
    margin: 0;
    padding: 0;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .card {
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .card + .card {
    padding-top: 12px;
    border-top: 1px solid var(--selected);
  }
  h3,
  .card h4 {
    margin: 0;
    font-size: 1em;
  }
  /* The button lines up with the input, not the label above it. */
  .row {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: 8px;
  }
  label {
    display: flex;
    flex-direction: column;
    gap: 3px;
    min-width: 0;
  }
  .row > label {
    flex: 1 1 180px;
  }
  .scoped {
    gap: 0;
  }
  .scoped .row {
    position: relative;
  }
  .scoped .row:has(.reset) input {
    padding-inline-end: 3.4em;
  }
  .scoped .row .reset {
    position: absolute;
    right: 5px;
  }
  .scoped .row:not(:focus-within):not(:hover) .reset {
    opacity: 0;
  }
  .scoped .scalar {
    padding: 10px 0;
  }
  .scoped .scalar + .scalar {
    border-top: 1px solid var(--selected);
  }
  .scoped .row {
    flex-wrap: nowrap;
    align-items: center;
  }
  .scoped .row label {
    display: grid;
    grid-template-columns: minmax(6em, 1fr) minmax(0, 1.6fr);
    align-items: center;
    gap: 12px;
  }
  .scoped .row label > span {
    color: var(--text);
    font-size: inherit;
  }
  .scoped .scalar:not(.active) .hint:not(.invalid) {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
  }
  .scalar .hint {
    margin-top: 5px;
  }
  .reset {
    color: var(--muted);
    background: none;
    border: 0;
    padding-inline: 3px;
    font-size: var(--type-sm);
  }
  .boolean {
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto;
    align-items: center;
    gap: 5px 8px;
  }
  .boolean label {
    display: flex;
    flex-direction: row;
    align-items: center;
    gap: 8px;
  }
  .boolean input {
    accent-color: var(--accent);
    width: 1em;
    padding: 0;
    background: none;
    border: 0;
  }
  .boolean .hint {
    grid-column: 1 / -1;
  }
  .pairs {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }
  .pair {
    display: grid;
    grid-template-columns: minmax(0, 1fr) minmax(0, 1.6fr) auto;
    gap: 6px;
    align-items: center;
  }
  .choices {
    display: grid;
    grid-template-columns: max-content minmax(0, 12em);
    gap: 4px 12px;
    align-items: center;
  }
  .choices > .label {
    grid-column: 1 / -1;
  }
  .choices > label {
    display: contents;
  }
  select.unset {
    color: var(--muted);
  }
  label > span,
  .label {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  input,
  select {
    background: var(--field);
    color: var(--text);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 8px;
    font: inherit;
    min-width: 0;
  }
  select option {
    color: var(--text);
  }
  input[aria-invalid='true'],
  select[aria-invalid='true'] {
    border-color: var(--danger);
  }
  input:focus-visible,
  select:focus-visible,
  button:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 1px;
  }
  button {
    background: var(--field);
    color: var(--text);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 12px;
    font: inherit;
    cursor: pointer;
  }
  button.primary {
    background: var(--accent);
    color: var(--surface);
    border-color: var(--accent);
  }
  button:disabled {
    opacity: 0.5;
    cursor: default;
  }
  button.icon {
    padding: 4px 8px;
    background: none;
    border-color: transparent;
    color: var(--faint);
  }
  button.icon:hover:not(:disabled) {
    color: var(--danger);
    background: color-mix(in oklab, var(--danger) 12%, transparent);
  }
  button.link {
    align-self: flex-start;
    padding: 0;
    border: 0;
    background: none;
    color: var(--accent);
    text-decoration: underline;
    text-underline-offset: 2px;
  }
  /* A footer on the scroller's bottom edge: it covers the content's bottom
     padding and side padding, so nothing shows below or beside it. */
  .bar {
    --pad-x: var(--content-pad-x, 0px);
    --pad-bottom: var(--content-pad-bottom, 0px);
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
    position: sticky;
    bottom: calc(-1 * var(--pad-bottom));
    z-index: 2;
    margin: 0 calc(-1 * var(--pad-x)) calc(-1 * var(--pad-bottom));
    padding: 12px var(--pad-x) max(12px, env(safe-area-inset-bottom));
    background: var(--surface);
    border-top: 1px solid var(--selected);
  }
  .banner {
    padding: 8px 10px;
    border: 1px solid var(--selected);
    border-radius: 6px;
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
  }
  .banner.bad {
    border-color: var(--danger, var(--accent));
  }
  .banner p {
    margin: 0;
    flex: 1 1 200px;
    overflow-wrap: anywhere;
  }
  .ok {
    color: var(--muted);
  }
  @media (max-width: 760px) {
    input,
    select {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
