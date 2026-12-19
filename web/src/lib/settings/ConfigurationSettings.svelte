<script lang="ts">
  import SettingsPanel from './SettingsPanel.svelte';
  import { effectiveBoolean } from './configuration.js';
  import SettingsPane from './SettingsPane.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Checkbox from '../ui/parts/Checkbox.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import InputGroup from '../ui/parts/InputGroup.svelte';
  import Select from '../ui/parts/Select.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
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
    <div class="alert" data-tone="danger" role="alert">
      <Icon name="circle-alert" />
      <p>Could not read settings: {loadError}</p>
      <Button size="sm" onclick={load} disabled={loading}>retry</Button>
    </div>
  {:else if !base}
    <p class="muted">Loading…</p>
  {:else}
    {#if stale}
      <div class="alert" data-tone="danger" role="alert">
        <Icon name="circle-alert" />
        <p>
          These settings changed elsewhere since you read them. Your edits are
          kept but not saved.
        </p>
        <Button size="sm" onclick={load} disabled={loading}>
          discard my edits and reload
        </Button>
      </div>
    {/if}
    {#if saveError}<div class="alert" data-tone="danger" role="alert">
        <Icon name="circle-alert" />
        <p>{saveError}</p>
      </div>{/if}
    {#each notice as warning}<div class="alert" data-tone="warning">
        <Icon name="triangle-alert" />
        <p>Warning: {warning}</p>
      </div>{/each}
    {#if !owner}<div class="filter">
        <InputGroup>
          <Icon name="search" />
          <input
            type="search"
            aria-label="filter extension settings"
            bind:value={filter}
            placeholder="section, setting or description"
            spellcheck="false"
          />
        </InputGroup>
      </div>{/if}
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
            <div class="section" class:scoped={!!owner}>
              {#if !owner}<div>
                  <h4>{section.label}</h4>
                  {#if section.description}<p class="hint">
                      {section.description}
                    </p>{/if}
                </div>{/if}
              {#if section.problem}<div
                  class="alert"
                  data-tone="danger"
                  role="alert"
                >
                  <Icon name="circle-alert" />
                  <p>{section.problem}</p>
                </div>{/if}
              {#each section.fields as field (field.key)}
                {@const key = id(section, field)}
                {@const text = drafts[key] ?? saved(field)}
                {#if field.kind === 'boolean'}
                  <div class="boolean">
                    <Checkbox
                      checked={booleanValue(field, key)}
                      desc="{field.description} (default {field.default === null
                        ? 'unset'
                        : String(field.default)})"
                      onchange={(event) =>
                        (booleanDrafts[key] = event.currentTarget.checked)}
                    >
                      {field.label}
                    </Checkbox>
                    {#if (Object.hasOwn(booleanDrafts, key) ? booleanDrafts[key] : field.value) !== null}
                      <Button
                        variant="ghost"
                        size="sm"
                        onclick={() => (booleanDrafts[key] = null)}
                        aria-label={`Reset ${field.label} to its default`}
                        title="Use the default"
                      >
                        reset
                      </Button>
                    {/if}
                  </div>
                {:else if field.kind === 'info'}
                  <div class="info">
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
                          <Input
                            mono={part === 'name'}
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
                        <Button
                          variant="ghost"
                          icon="x"
                          label="Remove {row.name || index + 1}"
                          onclick={() =>
                            editPairs(key, field, (rows) =>
                              rows.toSpliced(index, 1),
                            )}
                        />
                      </div>
                    {:else}
                      <p class="muted">None set.</p>
                    {/each}
                    <div>
                      <Button
                        class="add"
                        variant="ghost"
                        size="sm"
                        icon="plus"
                        onclick={() =>
                          editPairs(key, field, (rows) => [
                            ...rows,
                            { name: '', value: '' },
                          ])}
                      >
                        add an entry
                      </Button>
                    </div>
                    <p class="hint" class:invalid={!!problem}>
                      {field.description}{problem ? ` — ${problem.text}` : ''}
                    </p>
                  </div>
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
                      <label class="choice">
                        <span>{row.name}</span>
                        <Select
                          value={pick}
                          class={pick ? '' : 'unset'}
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
                        </Select>
                      </label>
                    {/each}
                    <p class="hint">{field.description}</p>
                  </div>
                {:else}
                  {@const wrong = parse(field, text) === undefined}
                  <div class="scalar">
                    <Field
                      label={field.label}
                      help="{field.description}{range(field)
                        ? ` (${range(field)})`
                        : ''}"
                      error={wrong
                        ? 'enter a whole number within safe range'
                        : ''}
                    >
                      {#snippet control({ id: fieldId, describedby, invalid })}
                        <div class="control">
                          <Input
                            id={fieldId}
                            aria-describedby={describedby}
                            aria-invalid={invalid}
                            value={text}
                            inputmode={field.kind === 'text' ||
                            field.kind === 'limit' ||
                            (field.minimum ?? 0) < 0
                              ? 'text'
                              : 'numeric'}
                            placeholder={field.default === null
                              ? ''
                              : String(field.default)}
                            spellcheck="false"
                            oninput={(event) =>
                              (drafts[key] = event.currentTarget.value)}
                          />
                          {#if text !== ''}<Button
                              variant="ghost"
                              size="sm"
                              onclick={() => (drafts[key] = '')}
                              aria-label={`Reset ${field.label} to its default`}
                              title="Use the default"
                            >
                              reset
                            </Button>{/if}
                        </div>
                      {/snippet}
                    </Field>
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
            <Button variant="ghost" size="sm" onclick={() => (filter = '')}>
              clear filter
            </Button>
          </p>
        {:else}
          <p class="muted">No settings to show.</p>
        {/if}
      {/each}
    </fieldset>
    {#if dirty || saving}
      <div class="bar">
        <span class="waiting">
          {otherEdits ? 'changes in several extensions wait' : 'changes wait'} to
          be saved
        </span>
        <Button
          variant="ghost"
          onclick={() => {
            drafts = {};
            booleanDrafts = {};
            pairDrafts = {};
            notice = [];
          }}
          disabled={!dirty || saving || loading}
        >
          {otherEdits ? 'revert all changes' : 'revert'}
        </Button>
        <Button
          variant="primary"
          busy={saving}
          onclick={save}
          disabled={!dirty || invalid || saving || loading || stale}
        >
          {otherEdits ? 'save all changes' : 'save'}
        </Button>
      </div>
    {:else if savedOnce && !saveError && !stale}
      <span class="ok" role="status" aria-label="Settings saved">
        <Icon name="check" size={14} />saved
      </span>
    {/if}
  {/if}
</SettingsPane>

<style>
  p {
    margin: 0;
  }
  .hint,
  .muted {
    color: var(--muted);
  }
  .hint {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .hint.invalid {
    color: var(--danger);
  }
  fieldset {
    display: flex;
    flex-direction: column;
    gap: 22px;
    min-width: 0;
    margin: 0;
    padding: 0;
    border: 0;
  }
  /* A section's fields stack 22px apart; sections after the first start at a rule. */
  .section {
    display: flex;
    flex-direction: column;
    gap: 22px;
    max-width: 520px;
  }
  .section + .section {
    padding-top: 22px;
    border-top: 1px solid var(--line);
  }
  h3 {
    margin: 0;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  h4 {
    margin: 0 0 var(--space-1);
    font-size: calc(var(--type-md) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .label {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .filter {
    max-width: 320px;
  }
  /* The reset button sits after the field, so the field keeps its 320px. */
  .control {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    max-width: calc(320px + var(--space-3) + 6em);
  }
  .control > :global(.input) {
    flex: 0 1 320px;
  }
  .boolean {
    display: flex;
    align-items: flex-start;
    justify-content: space-between;
    gap: var(--space-4);
  }
  .info {
    display: grid;
    gap: var(--space-3);
  }
  .pairs {
    display: grid;
    gap: var(--space-3);
  }
  .pair {
    display: grid;
    grid-template-columns: minmax(0, 1fr) minmax(0, 1.6fr) auto;
    align-items: center;
    gap: var(--space-3);
  }
  /* Quiet buttons hang into the gutter by their own inset. */
  .pair > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .pairs :global(.add) {
    margin-inline-start: calc(-1 * var(--inset));
  }
  .choices {
    display: grid;
    grid-template-columns: max-content minmax(0, 240px);
    align-items: center;
    gap: var(--space-3) var(--space-5);
  }
  .choices > .label,
  .choices > .hint {
    grid-column: 1 / -1;
  }
  .choice {
    display: contents;
  }
  .choices :global(.select.unset) {
    color: var(--muted);
  }
  .alert {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3) var(--space-5);
    padding: 10px 12px;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .alert > :global(.icon) {
    color: var(--danger);
  }
  .alert[data-tone='warning'] {
    background: var(--warning-soft);
  }
  .alert[data-tone='warning'] > :global(.icon) {
    color: var(--warning);
  }
  .alert p {
    flex: 1 1 200px;
    overflow-wrap: anywhere;
  }
  /* The save bar on the scroller's bottom edge: it covers the content's
     bottom and side padding, so nothing shows below or beside it. */
  .bar {
    --pad-x: var(--content-pad-x, 0px);
    --pad-bottom: var(--content-pad-bottom, 0px);
    position: sticky;
    bottom: calc(-1 * var(--pad-bottom));
    z-index: 2;
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
    margin: 0 calc(-1 * var(--pad-x)) calc(-1 * var(--pad-bottom));
    padding: 10px var(--pad-x) max(10px, env(safe-area-inset-bottom));
    background: var(--surface);
    border-top: 1px solid var(--line);
  }
  .waiting {
    flex: 1;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .ok {
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    color: var(--success);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
</style>
