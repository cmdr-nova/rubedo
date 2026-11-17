<script lang="ts">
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
    ondirty,
    onbusy,
    scrollRoot,
  }: {
    ondirty?: (dirty: boolean) => void;
    onbusy?: (busy: boolean) => void;
    scrollRoot?: HTMLElement;
  } = $props();

  const CATEGORIES: Record<DeclaredSettingsSection['category'], string> = {
    web_search: 'Web search',
    context: 'Context',
    agents: 'Agents',
    models_and_caching: 'Models and caching',
    tools: 'Tools',
  };
  const ORDER = Object.keys(
    CATEGORIES,
  ) as DeclaredSettingsSection['category'][];
  let form = $state<HTMLFieldSetElement>();
  let activeCategory = $state<DeclaredSettingsSection['category'] | null>(null);

  let base = $state<{ etag: string; value: DeclaredSettings } | null>(null);
  let loadError = $state('');
  let drafts = $state<Record<string, string>>({});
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
    const needle = filter.trim().toLowerCase();
    const has = (...texts: string[]) =>
      texts.some((text) => text.toLowerCase().includes(needle));
    const shown: {
      category: DeclaredSettingsSection['category'];
      sections: DeclaredSettingsSection[];
    }[] = [];
    for (const category of ORDER) {
      const inCategory = (base?.value.sections ?? []).filter(
        (section) => section.category === category,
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
    pairDrafts = {};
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
    const values: DeclaredSettingsPatch['values'] = {};
    for (const entry of entries)
      (values[entry.section.name] ??= {})[entry.field.key] =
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

  // At most the five declared categories are measured, once per animation
  // frame while scrolling/resizing. Nothing scans fields or history on scroll.
  $effect(() => {
    const categories = groups.map((group) => group.category);
    const root = scrollRoot;
    const element = form;
    if (!root || !element) return;
    const headings = [
      ...element.querySelectorAll<HTMLElement>('[data-category]'),
    ];
    let frame = 0;
    function update() {
      frame = 0;
      if (!root || !element?.checkVisibility() || !categories.length) return;
      const scale =
        root.getBoundingClientRect().height / root.offsetHeight || 1;
      const line =
        root.getBoundingClientRect().top + (categoryInset() + 8) * scale;
      let current = categories[0];
      for (const heading of headings) {
        if (heading.getBoundingClientRect().top <= line)
          current = heading.dataset.category as typeof current;
      }
      if (root.scrollTop + root.clientHeight >= root.scrollHeight - 2)
        current = categories.at(-1)!;
      activeCategory = current;
    }
    function schedule() {
      frame ||= requestAnimationFrame(update);
    }
    root.addEventListener('scroll', schedule, { passive: true });
    const resize = new ResizeObserver(schedule);
    resize.observe(root);
    resize.observe(element);
    schedule();
    return () => {
      root.removeEventListener('scroll', schedule);
      resize.disconnect();
      cancelAnimationFrame(frame);
    };
  });

  function categoryInset(): number {
    const outline =
      form?.parentElement?.querySelector<HTMLElement>('.categories');
    return outline &&
      scrollRoot &&
      getComputedStyle(outline).flexDirection === 'row'
      ? outline.offsetHeight +
          parseFloat(getComputedStyle(scrollRoot).paddingTop) +
          16
      : 16;
  }

  function jump(category: DeclaredSettingsSection['category']) {
    const heading = form?.querySelector<HTMLElement>(
      `[data-category="${category}"]`,
    );
    if (!scrollRoot || !heading) return;
    const root = scrollRoot.getBoundingClientRect();
    const scale = root.height / scrollRoot.offsetHeight || 1;
    scrollRoot.scrollTo({
      top:
        scrollRoot.scrollTop +
        (heading.getBoundingClientRect().top - root.top) / scale -
        categoryInset(),
      behavior: matchMedia('(prefers-reduced-motion: reduce)').matches
        ? 'auto'
        : 'smooth',
    });
  }

  function choices(section: DeclaredSettingsSection, field: DeclaredSetting) {
    const from = section.fields.find(
      (other) => other.key === field.options_from,
    );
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

<div class="pane">
  <p class="lede">
    Settings declared by the daemon and its extensions. Leave a field empty to
    use its default; changes apply to the next request that reads them.
  </p>
  {#if loadError}
    <div class="banner bad" role="alert">
      <p>Could not read settings: {loadError}</p>
      <button onclick={load} disabled={loading}>Retry</button>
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
        <button onclick={load} disabled={loading}
          >Discard my edits and reload</button
        >
      </div>
    {/if}
    {#if saveError}<div class="banner bad" role="alert">
        <p>{saveError}</p>
      </div>{/if}
    {#each notice as warning}<div class="banner">
        <p>Warning: {warning}</p>
      </div>{/each}
    <label class="filter">
      <span>Filter extension config</span>
      <input
        type="search"
        bind:value={filter}
        placeholder="section, setting or description"
        spellcheck="false"
      />
    </label>
    <div class="configuration-layout">
      <fieldset bind:this={form} disabled={saving || loading}>
        {#each groups as group (group.category)}
          <h3 class="cat" data-category={group.category}>
            {CATEGORIES[group.category]}
          </h3>
          {#each group.sections as section (section.name)}
            <div class="card">
              <h4>{section.label}</h4>
              {#if section.description}<p class="hint">
                  {section.description}
                </p>{/if}
              {#if section.problem}<div class="banner bad" role="alert">
                  <p>{section.problem}</p>
                </div>{/if}
              {#each section.fields as field (field.key)}
                {@const key = id(section, field)}
                {@const text = drafts[key] ?? saved(field)}
                {#if field.kind === 'map'}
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
                            )}>✕</button
                        >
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
                        ])}>+ add an entry</button
                    >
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
                      {@const pick = picks[row.name] ?? ''}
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
                          ? 'unset'
                          : `default ${field.default}`}
                        spellcheck="false"
                        aria-invalid={parse(field, text) === undefined}
                        oninput={(event) =>
                          (drafts[key] = event.currentTarget.value)}
                      />
                    </label>
                    <button
                      onclick={() => (drafts[key] = '')}
                      disabled={text === ''}
                      title="Use the default">Reset</button
                    >
                  </div>
                  <p class="hint">
                    {field.description}{range(field)
                      ? ` (${range(field)})`
                      : ''}{parse(field, text) === undefined
                      ? ' — enter a whole number within safe range'
                      : ''}
                  </p>
                {/if}
              {/each}
            </div>
          {/each}
        {:else}
          {#if filter.trim()}
            <p class="muted">
              No settings match “{filter.trim()}”.
              <button type="button" onclick={() => (filter = '')}
                >Clear filter</button
              >
            </p>
          {:else}
            <p class="muted">Nothing declares settings.</p>
          {/if}
        {/each}
      </fieldset>
      {#if groups.length}
        <nav class="categories" aria-label="Extension config categories">
          {#each groups as group (group.category)}
            <button
              type="button"
              aria-current={activeCategory === group.category
                ? 'location'
                : undefined}
              onclick={() => jump(group.category)}
              >{CATEGORIES[group.category]}</button
            >
          {/each}
        </nav>
      {/if}
    </div>
    <div class="bar">
      <button
        class="primary"
        onclick={save}
        disabled={!dirty || invalid || saving || loading || stale}
        >{saving ? 'Saving…' : 'Save'}</button
      >
      <button
        onclick={() => {
          drafts = {};
          pairDrafts = {};
          notice = [];
        }}
        disabled={!dirty || saving || loading}>Revert</button
      >
      {#if savedOnce && !dirty && !saving && !saveError && !stale}<span
          class="ok"
          role="status"
          aria-label="Settings saved">Saved</span
        >{/if}
    </div>
  {/if}
</div>

<style>
  .pane {
    display: flex;
    flex-direction: column;
    gap: calc(14px * var(--ui-scale, 1));
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale, 1));
  }
  .configuration-layout {
    display: grid;
    grid-template-columns: minmax(0, 1fr) 118px;
    gap: 22px;
    align-items: start;
  }
  .categories {
    position: sticky;
    top: 0;
    display: flex;
    flex-direction: column;
    gap: 4px;
    padding: 4px 0 8px 12px;
    border-left: 1px solid var(--selected);
    background: var(--surface);
  }
  .categories button {
    padding: 6px 8px;
    text-align: left;
    font-size: calc(var(--type-xs) * var(--ui-scale));
    line-height: 1.4;
    color: var(--muted);
    background: transparent;
    border: 0;
    border-radius: 6px;
  }
  .categories button:hover {
    background: var(--hover);
  }
  .categories button[aria-current] {
    color: var(--accent);
    background: var(--open-tint);
    font-weight: var(--weight-strong);
  }
  @container settings (max-width: 620px) {
    .configuration-layout {
      grid-template-columns: minmax(0, 1fr);
      gap: 14px;
    }
    .categories {
      grid-row: 1;
      flex-direction: row;
      overflow-x: auto;
      scrollbar-width: thin;
      padding: 8px 0;
      border-left: 0;
      border-bottom: 1px solid var(--selected);
      z-index: 1;
    }
    .categories button {
      flex: none;
      white-space: nowrap;
    }
  }
  .lede,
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
    gap: 14px;
  }
  .card {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 10px 12px;
    background: var(--surface);
    border: 1px solid var(--selected);
    border-radius: 8px;
  }
  .card h4,
  .cat {
    margin: 0;
    font-size: 1em;
  }
  .cat {
    color: var(--muted);
    text-transform: uppercase;
    letter-spacing: 0.06em;
    font-size: calc(var(--type-2xs) * var(--ui-scale));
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
