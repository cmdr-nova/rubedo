<script lang="ts">
  import { onMount } from 'svelte';
  import { models, profiles, type Model, type Profile } from './api';
  import { shortCount } from './context';

  // Unified provider + model selector with TUI-style fuzzy search across
  // provider names and model ids, character match highlights, ranking within
  // and across profile groups, and an effort segmented bar in the footer.
  let {
    profile = $bindable(),
    model = $bindable(),
    effort = $bindable(),
    currentProfile = null,
    currentModel = null,
    autofocus = false,
    onpick,
    oneffort,
  }: {
    profile: string | null;
    model: string | null;
    effort: string | null;
    /** The session's current provider, sorted first and tagged `current`. */
    currentProfile?: string | null;
    /** The session's current model id, tagged `current` on `currentProfile`. */
    currentModel?: string | null;
    autofocus?: boolean;
    /** Called when a model row is picked (clicked or Enter on the first/highlighted match). */
    onpick?: (profile: string, model: string, effort: string | null) => void;
    /** Called when an effort pill in the footer is clicked. */
    oneffort?: (effort: string) => void;
  } = $props();

  let all = $state<Profile[]>([]);
  let byProfile = $state<Record<string, Model[]>>({});
  let loading = $state(true);
  let problem = $state('');
  let query = $state('');
  let highlighted = $state(0);
  let input = $state<HTMLInputElement>();
  // svelte-ignore state_referenced_locally
  const pinFirst = currentProfile ?? profile;

  onMount(() => {
    if (autofocus) input?.focus();
    profiles()
      .then(async (found) => {
        all = found.profiles;
        if (!profile) {
          const def = found.profiles.find((p) => p.id === found.fallback) ?? found.profiles[0];
          if (def) {
            profile = def.id;
            model ??= def.model;
            effort ??= def.effort;
          }
        }
        await Promise.all(
          found.profiles.map((p) =>
            models(p.id)
              .then((items) => {
                byProfile = { ...byProfile, [p.id]: items };
                if (profile === p.id && !model && items[0]) model = items[0].id;
              })
              .catch(() => {
                byProfile = { ...byProfile, [p.id]: [] };
              }),
          ),
        );
      })
      .catch((error) => (problem = String((error as Error).message ?? error)))
      .finally(() => (loading = false));
  });

  /** Seed a profile's model list with its configured default + current model until /models finishes. */
  function rowsOf(p: Profile): Model[] {
    const loaded = byProfile[p.id] ?? [];
    const seen = new Set(loaded.map((m) => m.id));
    const seeds: Model[] = [];
    for (const id of [p.id === currentProfile ? currentModel : null, p.model]) {
      if (id && !seen.has(id)) {
        seen.add(id);
        seeds.push({
          id,
          label: id,
          efforts: [],
          default_context_tokens: null,
          effective_context_tokens: null,
          max_context_tokens: null,
          max_output_tokens: null,
          input_modalities: [],
          image_edge: null,
          raised: false,
          cap_key: `${p.id}/${id}`,
          cache_policy: { ttl_seconds: null, source: null },
          source: 'seed',
          observed_at: null,
        });
      }
    }
    return [...seeds, ...loaded];
  }

  const orderedProfiles = $derived(
    [...all].sort((a, b) => {
      if (a.id === pinFirst && b.id !== pinFirst) return -1;
      if (b.id === pinFirst && a.id !== pinFirst) return 1;
      return a.id.localeCompare(b.id);
    }),
  );

  // Port of cli/internal/tui/model_search.go: fuzzy match words against
  // model id and profile name, scoring exact id, word-start tier, and
  // consecutive/boundary character bonus, plus matched indices for highlighting.
  const SEP = /[\s\-_.:/]/;

  function searchKey(s: string): string {
    return s.toLowerCase().replace(/[\s\-_.:/]+/g, '');
  }

  function startTier(s: string, word: string): number {
    if (searchKey(s).startsWith(word)) return 2;
    for (let i = 1; i < s.length; i++) {
      if (SEP.test(s[i - 1]) && searchKey(s.slice(i)).startsWith(word)) return 1;
    }
    return 0;
  }

  function fuzzyWord(word: string, field: string): { score: number; hits: number[] } | null {
    const lower = field.toLowerCase();
    const hits: number[] = [];
    let score = 0;
    let at = 0;
    for (let i = 0; i < word.length; i++) {
      const ch = word[i];
      let idx = lower.indexOf(ch, at);
      while (idx >= 0 && SEP.test(lower[idx])) idx = lower.indexOf(ch, idx + 1);
      if (idx < 0) return null;
      if (idx === 0 || SEP.test(field[idx - 1])) score += 16;
      if (hits.length > 0 && idx === hits[hits.length - 1] + 1) score += 20;
      else if (hits.length > 0) score -= idx - hits[hits.length - 1] - 1;
      hits.push(idx);
      at = idx + 1;
    }
    return { score, hits };
  }

  type Rank = [number, number, number];

  function compareRank(a: Rank, b: Rank): number {
    return b[0] - a[0] || b[1] - a[1] || b[2] - a[2];
  }

  function matchModel(words: string[], pId: string, mId: string): { rank: Rank; hits: Set<number> } | null {
    if (!words.length) return { rank: [0, 0, 0], hits: new Set() };
    const whole = words.join('');
    const exact = whole === searchKey(mId) || whole === searchKey(pId) || whole === searchKey(pId + mId) ? 1 : 0;
    let tierSum = 0;
    let scoreSum = 0;
    const hits = new Set<number>();
    for (const word of words) {
      const onId = fuzzyWord(word, mId);
      const onProf = fuzzyWord(word, pId);
      if (!onId && !onProf) return null;
      const rId: Rank | null = onId ? [0, startTier(mId, word), onId.score] : null;
      const rProf: Rank | null = onProf ? [0, startTier(pId, word), onProf.score] : null;
      if (rId && (!rProf || compareRank(rId, rProf) <= 0)) {
        tierSum += rId[1];
        scoreSum += rId[2];
        for (const h of onId!.hits) hits.add(h);
      } else if (rProf) {
        tierSum += rProf[1];
        scoreSum += rProf[2];
      }
    }
    return { rank: [exact, tierSum, scoreSum], hits };
  }

  function splitSegments(text: string, hits: Set<number>): { text: string; hit: boolean }[] {
    if (!hits.size) return [{ text, hit: false }];
    const out: { text: string; hit: boolean }[] = [];
    let start = 0;
    let marked = hits.has(0);
    for (let i = 1; i < text.length; i++) {
      const m = hits.has(i);
      if (m !== marked) {
        out.push({ text: text.slice(start, i), hit: marked });
        start = i;
        marked = m;
      }
    }
    out.push({ text: text.slice(start), hit: marked });
    return out;
  }

  const groups = $derived.by(() => {
    const words = query
      .trim()
      .split(/\s+/)
      .map(searchKey)
      .filter(Boolean);

    const rawGroups: {
      profile: Profile;
      best: Rank;
      scored: { profile: string; model: Model; hits: Set<number>; rank: Rank }[];
    }[] = [];

    for (const p of orderedProfiles) {
      const scored: { profile: string; model: Model; hits: Set<number>; rank: Rank }[] = [];
      for (const m of rowsOf(p)) {
        const matched = matchModel(words, p.id, m.id);
        if (matched) scored.push({ profile: p.id, model: m, hits: matched.hits, rank: matched.rank });
      }
      if (!scored.length) continue;
      if (words.length) scored.sort((a, b) => compareRank(a.rank, b.rank));
      rawGroups.push({ profile: p, best: scored[0].rank, scored });
    }

    if (words.length) {
      rawGroups.sort((a, b) => compareRank(a.best, b.best));
    }

    let idx = 0;
    return rawGroups.map((g) => ({
      profile: g.profile,
      items: g.scored.map((s) => ({
        profile: s.profile,
        model: s.model,
        hits: s.hits,
        flatIndex: idx++,
      })),
    }));
  });

  const flat = $derived(groups.flatMap((g) => g.items));

  $effect(() => {
    query;
    highlighted = 0;
  });

  const activeModelRecord = $derived(
    (profile ? byProfile[profile]?.find((m) => m.id === model) : undefined) ?? null,
  );
  const efforts = $derived(activeModelRecord?.efforts ?? []);

  function nextEffortFor(pId: string, m: Model): string | null {
    const avail = m.efforts.map((e) => e.id);
    if (!avail.length) {
      if (pId === profile) return effort;
      return all.find((p) => p.id === pId)?.effort ?? effort;
    }
    if (effort && avail.includes(effort)) return effort;
    const profDef = all.find((p) => p.id === pId)?.effort;
    if (profDef && avail.includes(profDef)) return profDef;
    if (avail.includes('medium')) return 'medium';
    return avail[0] ?? null;
  }

  function selectRow(pId: string, m: Model) {
    const nextEff = nextEffortFor(pId, m);
    profile = pId;
    model = m.id;
    effort = nextEff;
    onpick?.(pId, m.id, nextEff);
  }

  function selectEffort(nextEff: string) {
    effort = nextEff;
    oneffort?.(nextEff);
  }

  function effortTone(level: string): string {
    switch (level) {
      case 'none':
      case 'off':
        return 'none';
      case 'minimal':
      case 'extra-low':
      case 'low':
        return 'low';
      case 'medium':
        return 'medium';
      case 'high':
        return 'high';
      case 'xhigh':
      case 'max':
        return 'xhigh';
      default:
        return 'medium';
    }
  }

  function keydown(event: KeyboardEvent) {
    if (event.key === 'ArrowDown') {
      if (!flat.length) return;
      event.preventDefault();
      highlighted = (highlighted + 1) % flat.length;
      return;
    }
    if (event.key === 'ArrowUp') {
      if (!flat.length) return;
      event.preventDefault();
      highlighted = (highlighted + flat.length - 1) % flat.length;
      return;
    }
    if (event.key === 'Enter' && !event.isComposing) {
      const target = flat[highlighted] ?? flat[0];
      if (!target) return;
      event.preventDefault();
      event.stopPropagation();
      selectRow(target.profile, target.model);
    }
  }
</script>

<div class="selector">
  <div class="search">
    <span class="prompt" aria-hidden="true">❯</span>
    <input
      bind:this={input}
      bind:value={query}
      onkeydown={keydown}
      type="text"
      placeholder="filter by model or provider…"
      spellcheck="false"
      autocomplete="off"
      aria-label="filter models or providers"
    />
  </div>

  <div class="list nowheel holds-wheel" role="listbox" aria-label="models">
    {#each groups as group (group.profile.id)}
      <div class="group-head">
        <span>{group.profile.id}</span>
        <span class="count">{group.items.length}</span>
      </div>
      {#each group.items as item (`${item.profile}:${item.model.id}`)}
        {@const isCurrent = currentProfile !== null
          ? item.profile === currentProfile && item.model.id === currentModel
          : item.profile === profile && item.model.id === model}
        {@const isSelected = item.profile === profile && item.model.id === model}
        {@const ctx = item.model.effective_context_tokens ?? item.model.default_context_tokens}
        <button
          type="button"
          role="option"
          class="row"
          class:selected={isSelected}
          class:highlighted={item.flatIndex === highlighted && query.trim().length > 0}
          aria-selected={isSelected}
          onpointerenter={() => (highlighted = item.flatIndex)}
          onclick={() => selectRow(item.profile, item.model)}
        >
          <span class="name">
            <span class="id">
              {#each splitSegments(item.model.id, item.hits) as seg}
                {#if seg.hit}<mark>{seg.text}</mark>{:else}{seg.text}{/if}
              {/each}
            </span>
            {#if isCurrent}
              <span class="tag current">current</span>
            {/if}
          </span>
          {#if ctx}
            <span class="ctx">{shortCount(ctx)}</span>
          {/if}
        </button>
      {/each}
    {:else}
      <p class="empty">{loading ? 'loading models…' : 'no models match'}</p>
    {/each}
  </div>

  {#if efforts.length}
    <div class="foot">
      <div class="efforts" role="radiogroup" aria-label="effort">
        {#each efforts as option (option.id)}
          <button
            type="button"
            role="radio"
            class="tone-{effortTone(option.id)}"
            aria-checked={effort === option.id}
            onclick={() => selectEffort(option.id)}
          >{option.id}</button>
        {/each}
      </div>
    </div>
  {/if}
  {#if problem}<p class="problem">{problem}</p>{/if}
</div>

<style>
  .selector {
    display: flex;
    flex-direction: column;
    height: var(--selector-height, 320px);
    overflow: hidden;
    background: var(--surface);
    border-radius: 12px;
    box-shadow: inset 0 0 0 1px color-mix(in oklab, var(--text) 9%, transparent);
  }
  .search {
    display: flex;
    align-items: center;
    gap: 7px;
    padding: 8px 11px;
    background: var(--title-bar);
    border-bottom: 1px solid color-mix(in oklab, var(--text) 7%, transparent);
  }
  .prompt {
    color: var(--accent);
    font-family: var(--mono);
    font-size: calc(12.5px * var(--ui-scale));
    font-weight: 700;
  }
  .search input {
    flex: 1;
    min-width: 0;
    padding: 0;
    color: var(--text);
    font: inherit;
    font-size: calc(13px * var(--ui-scale));
    background: none;
    border: 0;
    outline: 0;
  }
  .search input::placeholder {
    color: var(--faint);
  }
  @media (max-width: 760px) {
    .search input {
      font-size: max(16px, calc(14px * var(--ui-scale)));
    }
  }
  .list {
    flex: 1;
    min-height: 0;
    display: flex;
    flex-direction: column;
    gap: 1px;
    padding: 5px;
    overflow-y: auto;
    overscroll-behavior: contain;
  }
  .group-head {
    display: flex;
    align-items: baseline;
    gap: 6px;
    padding: 7px 10px 3px;
    color: color-mix(in oklab, var(--text) 65%, var(--muted));
    font-size: calc(11px * var(--ui-scale));
    font-weight: 600;
    line-height: 1.2;
    letter-spacing: -0.01em;
  }
  .group-head .count {
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(10.5px * var(--ui-scale));
    font-weight: 500;
    font-variant-numeric: tabular-nums;
  }
  .group-head::after {
    content: '';
    flex: 1;
    align-self: center;
    height: 1px;
    background: color-mix(in oklab, var(--text) 12%, transparent);
  }
  .row {
    position: relative;
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto;
    align-items: center;
    gap: 10px;
    width: 100%;
    padding: 6px 10px;
    color: var(--text);
    font: inherit;
    text-align: left;
    background: none;
    border: 0;
    border-radius: 8px;
    cursor: pointer;
  }
  .row:hover,
  .row.highlighted {
    background: var(--hover);
  }
  .row.selected {
    background: color-mix(in oklab, var(--accent) 15%, transparent);
  }
  .row.selected::before {
    content: '';
    position: absolute;
    top: 6px;
    bottom: 6px;
    left: 2px;
    width: 2.5px;
    background: var(--accent);
    border-radius: 2px;
  }
  .name {
    display: flex;
    align-items: center;
    gap: 7px;
    min-width: 0;
    font-family: var(--mono);
    font-size: calc(12px * var(--ui-scale));
  }
  .row.selected .id {
    font-weight: 600;
  }
  .id {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .id mark {
    padding: 0;
    color: var(--accent);
    font-weight: 650;
    background: none;
  }
  .tag {
    flex: none;
    padding: 1px 5px;
    font-family: var(--sans);
    font-size: calc(10px * var(--ui-scale));
    font-weight: 600;
    border-radius: 4px;
  }
  .tag.current {
    color: var(--added);
    background: color-mix(in oklab, var(--added) 16%, transparent);
  }
  .ctx {
    flex: none;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(11px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .empty {
    margin: 0;
    padding: 14px 10px;
    color: var(--faint);
    font-size: calc(12px * var(--ui-scale));
    text-align: center;
  }
  .foot {
    display: flex;
    align-items: center;
    padding: 7px 11px;
    background: var(--title-bar);
    border-top: 1px solid color-mix(in oklab, var(--text) 7%, transparent);
  }
  .efforts {
    display: flex;
    flex: 1;
    align-items: center;
    gap: 3px;
    padding: 2.5px;
    background: var(--well);
    border-radius: 8px;
  }
  .efforts button {
    flex: 1;
    padding: 3.5px 8px;
    color: var(--muted);
    font: inherit;
    font-family: var(--mono);
    font-size: calc(11px * var(--ui-scale));
    text-align: center;
    background: none;
    border: 0;
    border-radius: 6px;
    cursor: pointer;
    transition: background-color 120ms ease, color 120ms ease;
  }
  .efforts button:hover {
    color: var(--text);
  }
  .efforts button.tone-none {
    font-weight: 400;
  }
  .efforts button.tone-low {
    font-weight: 430;
  }
  .efforts button.tone-medium {
    font-weight: 540;
  }
  .efforts button.tone-high {
    font-weight: 660;
  }
  .efforts button.tone-xhigh {
    font-weight: 800;
    letter-spacing: 0.01em;
  }
  .efforts [aria-checked='true'] {
    --tone: var(--accent);
    --pill-mix: 18%;
    color: var(--tone);
    background: color-mix(in oklab, var(--tone) var(--pill-mix), var(--surface));
  }
  .efforts button.tone-none[aria-checked='true'] {
    --tone: var(--muted);
    --pill-mix: 10%;
  }
  .efforts button.tone-low[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.68 calc(c * 0.6) calc(h - 14));
    --pill-mix: 10%;
  }
  .efforts button.tone-medium[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.76 calc(c * 1) h);
    --pill-mix: 18%;
  }
  .efforts button.tone-high[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.84 calc(c * 1.45) calc(h + 14));
    --pill-mix: 26%;
    box-shadow: inset 0 0 0 1px color-mix(in oklab, var(--tone) 38%, transparent);
  }
  .efforts button.tone-xhigh[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.93 calc(c * 1.75) calc(h + 26));
    --pill-mix: 38%;
    box-shadow:
      inset 0 0 0 1.5px color-mix(in oklab, var(--tone) 68%, transparent),
      0 0 10px color-mix(in oklab, var(--tone) 22%, transparent);
  }
  :global(:root[data-albedo-theme='light']) .efforts button.tone-low[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.58 calc(c * 0.7) calc(h - 10));
  }
  :global(:root[data-albedo-theme='light']) .efforts button.tone-medium[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.5 calc(c * 1.05) h);
  }
  :global(:root[data-albedo-theme='light']) .efforts button.tone-high[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.43 calc(c * 1.35) calc(h + 12));
  }
  :global(:root[data-albedo-theme='light']) .efforts button.tone-xhigh[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.36 calc(c * 1.6) calc(h + 22));
  }
  .problem {
    margin: 0;
    padding: 6px 11px;
    color: var(--danger);
    font-size: calc(12px * var(--ui-scale));
  }
</style>
