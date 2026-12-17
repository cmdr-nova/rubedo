<script lang="ts">
  import { onDestroy, tick } from 'svelte';
  import {
    ApiError,
    browse,
    createSession,
    knownHosts,
    models,
    personaWithEtag,
    personas,
    promptsForPersona,
    profiles,
    recentWorkspaces,
    sendMessage,
    uuidv7,
    type Directory,
    type Model,
    type Persona,
    type PersonaDetail,
    type Profile,
    type LoginTerms,
    type RecentWorkspace,
    type Session,
  } from './api';
  import { boards } from './board/boards.svelte';
  import TermsDialog from './TermsDialog.svelte';
  import { terms } from './runtime/terms.svelte';
  import { effortTone } from './transcript/context';
  import EffortBar from './EffortBar.svelte';
  import {
    bareHost,
    folderRequest,
    hostRows,
    parseQuery,
    splitHost,
    upQuery,
  } from './chat/folderQuery';
  import { homePath, rank } from './ui/format';
  import {
    effortChoices,
    effectiveEffort,
    choiceForLevel,
    modelName,
    startingEffort,
  } from './ui/modelEffort';
  import {
    isPersonaSelectionBlocked,
    resolvedPersonaEffort,
    resolvedPersonaModel,
    syncResolvedPersonaRow,
  } from './sessions/newSessionPersona';
  import { dismissal, fitted, keepFocus } from './ui/popover';
  import { sessions } from './sessions/sessions.svelte';

  // Starting a session as three cards, one question each: where, which
  // model, what to do. The trail along the top says what was picked and
  // leads back to each card; Esc steps back. A dialog on the canvas, the
  // whole screen on a phone.
  let { onclose }: { onclose: () => void } = $props();

  // `inside` is a listed folder you can open; the listed folder itself has it false.
  type FolderRow = {
    key: string;
    name: string;
    note: string;
    location: string | null;
    complete: string;
    inside?: boolean;
  };
  type ModelRow = {
    key: string;
    profile: string;
    model: string;
    label: string;
    efforts: string[] | null;
    defaultEffort: string | null;
    defaultEffortSource: string | null;
    cyberAccess: null | 'daybreak_blue';
    blueReason: string | null;
  };

  const QUESTIONS = ['where to?', 'which model?', 'what should we do?'];
  const USED = 3;

  let dialog = $state<HTMLDialogElement>();
  let step = $state(0);
  let stepAtKey = 0;

  let recent = $state.raw<RecentWorkspace[]>([]);
  let hosts = $state.raw<string[]>([]);
  let hostStates = $state.raw<Record<string, string>>({});
  let listings = $state.raw<Record<string, Directory | Error | null>>({});
  let query = $state('');
  let hi = $state(0);
  let folder = $state<string | null>(null);
  let hostOpen = $state(false);
  let hostQuery = $state('');
  let hostHi = $state(0);
  let hostWrap = $state<HTMLElement>();

  $effect(() =>
    hostOpen
      ? dismissal(
          (target) => !!hostWrap?.contains(target),
          () => (hostOpen = false),
        )
      : undefined,
  );

  let all = $state.raw<Profile[]>([]);
  let fallback = $state<string | null>(null);
  let catalog = $state.raw<Record<string, Model[]>>({});
  let filter = $state('');
  let highlighted = $state<string | null>(null);
  let picked = $state<ModelRow | null>(null);
  let effort = $state<string | null>('inherit');
  let personaRows = $state<Persona[]>([]);
  let personaId = $state('');
  let selectedPersonaDetail = $state<PersonaDetail | null>(null);
  let personaResolving = $state(false);
  let personaLoading = $state(false);
  let personaProblem = $state('');
  let personaDiscovery = 0;

  let text = $state('');
  let starting = $state(false);
  let choiceLocked = $state(false);
  let problem = $state('');
  let startDetail = $state('');
  let made: Session | null = null;
  const sendId = uuidv7();
  const futureSessionId = uuidv7();

  onDestroy(keepFocus());

  $effect(() => {
    dialog?.showModal();
    knownHosts().then(
      (found) => {
        hosts = found.map((host) => host.target);
        hostStates = Object.fromEntries(
          found.map((host) => [bareKey(host.target), host.state]),
        );
      },
      () => {},
    );
    profiles()
      .then(async (found) => {
        const entries = await Promise.all(
          found.profiles.map((p) =>
            models(p.id, futureSessionId, true).then(
              (items) => [p.id, items] as const,
              (error) => {
                problem = `couldn't verify model access for ${p.id}: ${String((error as Error).message ?? error)}`;
                return [p.id, [] as Model[]] as const;
              },
            ),
          ),
        );
        catalog = Object.fromEntries(entries);
        all = found.profiles;
        fallback = found.fallback ?? found.profiles[0]?.id ?? null;
      })
      .catch(
        (error) =>
          (problem = `couldn't load provider setups: ${String((error as Error).message ?? error)}`),
      );
  });

  $effect(() => {
    const request = new AbortController();
    recent = [];
    recentWorkspaces(sessions.defaults.worktree, request.signal).then(
      (found) => {
        if (!request.signal.aborted) recent = found;
      },
      () => {},
    );
    return () => request.abort();
  });

  // where

  const parsed = $derived(parseQuery(query));
  const listed = $derived(
    parsed.kind === 'listing' ? folderRequest(parsed.dir) : null,
  );
  const listing = $derived(listed ? listings[listed] : undefined);

  $effect(() => {
    const location = listed;
    if (!location || location in listings) return;
    listings = { ...listings, [location]: null };
    browse(location).then(
      (found) => (listings = { ...listings, [location]: found }),
      (error) =>
        (listings = {
          ...listings,
          [location]: error instanceof Error ? error : new Error(String(error)),
        }),
    );
  });

  /** A location as it reads in the field: a local one under ~, a remote one led by its host. */
  function typedOf(location: string): string {
    const [host, path] = splitHost(location);
    return host ? `${host}:${homePath(path)}` : homePath(location);
  }

  function nameOf(location: string): string {
    const [, path] = splitHost(location);
    return path.replace(/\/+$/, '').split('/').pop() || path;
  }

  const bareKey = (host: string) => bareHost(host).toLowerCase();

  function uniqueByBare(list: string[]): string[] {
    const seen = new Set<string>();
    return list.filter((h) => {
      const key = bareKey(h);
      if (seen.has(key)) return false;
      seen.add(key);
      return true;
    });
  }

  function isOfflineHost(host: string): boolean {
    const state = hostStates[bareKey(host)];
    return (
      state === 'unreachable' ||
      state === 'unsupported' ||
      state === 'needs_auth'
    );
  }

  function offlineLast(list: string[]): string[] {
    return [
      ...list.filter((h) => !isOfflineHost(h)),
      ...list.filter(isOfflineHost),
    ];
  }

  // Remote hosts sessions worked on lead, followed by the daemon's ssh config and known_hosts; offline hosts sort last.
  const recentHosts = $derived(
    offlineLast(
      uniqueByBare(
        recent.flatMap((entry) => splitHost(entry.location)[0] ?? []),
      ),
    ),
  );
  const known = $derived(offlineLast(uniqueByBare([...recentHosts, ...hosts])));
  const recentBare = $derived(new Set(recentHosts.map(bareKey)));
  const activeHost = $derived(splitHost(query)[0]);
  const chipHosts = $derived.by(() => {
    const base = known.slice(0, 2);
    if (activeHost && !base.some((h) => bareKey(h) === bareKey(activeHost))) {
      return [activeHost, ...base.slice(0, 1)];
    }
    return base;
  });
  const menuHosts = $derived.by(() => {
    const q = hostQuery.trim();
    const matched = rank(known, q, bareHost);
    if (q && !q.includes('/') && !/\s/.test(q)) {
      const clean = q.replace(/:.*$/, '');
      const key = clean.toLowerCase();
      if (
        clean &&
        !known.some((h) => h.toLowerCase() === key || bareKey(h) === key)
      ) {
        return [...matched, `+${clean}`];
      }
    }
    return matched;
  });

  function pickHost(target: string | null) {
    hostOpen = false;
    hostQuery = '';
    hostHi = 0;
    if (!target) {
      setQuery('');
      return;
    }
    const clean = target.startsWith('+') ? target.slice(1) : target;
    setQuery(`${clean}:`);
  }

  function hostMenuKey(event: KeyboardEvent) {
    const move = moveOf(event);
    if (move) {
      event.preventDefault();
      event.stopPropagation();
      if (menuHosts.length)
        hostHi = (hostHi + move + menuHosts.length) % menuHosts.length;
    } else if (event.key === 'Enter' && !event.isComposing) {
      event.preventDefault();
      event.stopPropagation();
      if (menuHosts[hostHi]) pickHost(menuHosts[hostHi]);
    } else if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      hostOpen = false;
    }
  }

  const folderRows = $derived.by((): FolderRow[] => {
    if (parsed.kind === 'listing') {
      if (!listing || listing instanceof Error) return [];
      const hidden = parsed.segment.startsWith('.');
      const items = listing.items.filter((item) => hidden || !item.hidden);
      const here = parsed.segment
        ? []
        : [
            {
              key: `here:${listing.directory}`,
              name: nameOf(listing.directory),
              note: 'current',
              location: listing.directory,
              complete: parsed.dir,
              inside: false,
            },
          ];
      const children = rank(items, parsed.segment, (item) => item.name).map(
        (item) => ({
          key: item.location,
          name: item.name,
          note: item.vcs ?? '',
          location: item.location,
          complete: parsed.dir + item.name,
          inside: true,
        }),
      );
      return [...here, ...children];
    }
    const folders =
      parsed.kind === 'recent'
        ? rank(recent, parsed.segment, (entry) => nameOf(entry.location))
        : [];
    return [
      ...folders.map((entry) => {
        const [host, path] = splitHost(entry.location);
        return {
          key: entry.location,
          name: nameOf(entry.location),
          note: host
            ? `on ${bareHost(host)}`
            : homePath(path.replace(/\/[^/]*\/?$/, '')) || '/',
          location: entry.location,
          complete: typedOf(entry.location),
        };
      }),
      ...hostRows(parsed, known).map((host) => ({
        key: `host:${host}`,
        name: bareHost(host),
        note: host.includes('@') ? host.slice(0, host.lastIndexOf('@')) : '',
        location: null,
        complete: `${host}:`,
      })),
    ];
  });

  const ghost = $derived.by(() => {
    const row = folderRows[hi];
    if (
      !query ||
      !row ||
      !row.complete.toLowerCase().startsWith(query.toLowerCase())
    )
      return '';
    return row.complete.slice(query.length);
  });

  function setQuery(next: string) {
    query = next;
    hi = 0;
    revealHighlight();
  }

  function choose(row: FolderRow | undefined) {
    if (!row || choiceLocked) return;
    if (!row.location) return setQuery(row.complete);
    folder = row.location;
    const generation = ++personaDiscovery;
    personaLoading = true;
    personaProblem = '';
    personaRows = [];
    personaId = '';
    selectedPersonaDetail = null;
    personaResolving = false;
    effort = 'inherit';
    personas(row.location)
      .then(
        (found) => {
          if (generation === personaDiscovery) personaRows = found;
        },
        (error) => {
          if (
            generation === personaDiscovery &&
            !(error instanceof ApiError && error.status === 404)
          )
            personaProblem = `Could not load personas: ${String((error as Error).message ?? error)}`;
        },
      )
      .finally(() => {
        if (generation === personaDiscovery) personaLoading = false;
      });
    step = 1;
    highlighted = picked?.key ?? null;
    filter = '';
    revealHighlight();
  }

  const moveOf = (event: KeyboardEvent): number | undefined =>
    ({ ArrowDown: 1, ArrowUp: -1 })[event.key] ??
    (event.ctrlKey ? { n: 1, p: -1 }[event.key] : undefined);
  const caretAtEnd = (field: HTMLInputElement) =>
    field.selectionStart === field.value.length &&
    field.selectionEnd === field.value.length;

  function whereKey(event: KeyboardEvent) {
    const move = moveOf(event);
    if (move) {
      event.preventDefault();
      if (folderRows.length) {
        hi = (hi + move + folderRows.length) % folderRows.length;
        revealHighlight();
      }
    } else if (event.key === 'Enter' && !event.isComposing) {
      event.preventDefault();
      choose(folderRows[hi]);
    } else if (event.key === 'Tab' && !event.shiftKey) {
      const row = folderRows[hi];
      if (!row || row.inside === false) return;
      event.preventDefault();
      setQuery(row.location ? `${row.complete}/` : row.complete);
    } else if (
      event.key === 'Backspace' &&
      query.endsWith('/') &&
      query.length > 2 &&
      caretAtEnd(event.currentTarget as HTMLInputElement)
    ) {
      event.preventDefault();
      setQuery(upQuery(query));
    }
  }

  // which model

  const profileOf = (id: string) => all.find((p) => p.id === id);

  function rowOf(profile: string, model: string, blue = false): ModelRow {
    const entry = catalog[profile]?.find((m) => m.id === model);
    return {
      key: `${profile}/${model}${blue ? ':daybreak_blue' : ''}`,
      profile,
      model,
      label: entry?.label || model,
      efforts: entry ? entry.efforts : null,
      defaultEffort: entry?.default_effort ?? null,
      defaultEffortSource: entry?.default_effort_source ?? null,
      cyberAccess: blue ? 'daybreak_blue' : null,
      blueReason:
        !blue && entry?.cyber_access?.status === 'unknown'
          ? (entry.cyber_access.detail ?? 'Catalog metadata is unavailable')
          : null,
    };
  }

  function rowsOf(profile: string, model: string): ModelRow[] {
    const entry = catalog[profile]?.find((m) => m.id === model);
    return [
      rowOf(profile, model),
      ...(entry?.cyber_access?.status === 'supported'
        ? [rowOf(profile, model, true)]
        : []),
    ];
  }

  const personaModel = $derived(resolvedPersonaModel(selectedPersonaDetail));
  const personaBlocked = $derived(
    isPersonaSelectionBlocked({
      loading: personaLoading,
      resolving: personaResolving,
      personaId,
      detail: selectedPersonaDetail,
    }),
  );

  // Keep the imported default available when its known profile omits it.
  const everyModel = $derived.by(() => {
    const rows = all.flatMap((p) =>
      catalog[p.id]?.length
        ? catalog[p.id].flatMap((m) => rowsOf(p.id, m.id))
        : p.model
          ? [rowOf(p.id, p.model)]
          : [],
    );
    if (personaModel) {
      const profile = all.find((p) => personaModel.startsWith(`${p.id}/`));
      if (profile) {
        const model = personaModel.slice(profile.id.length + 1);
        if (
          !rows.some((row) => row.profile === profile.id && row.model === model)
        )
          rows.unshift(rowOf(profile.id, model));
      }
    }
    return rows;
  });

  function choosePersona(id: string) {
    const generation = ++personaDiscovery;
    personaId = id;
    personaProblem = '';
    personaResolving = false;
    selectedPersonaDetail = null;
    picked = null;
    highlighted = null;
    effort = 'inherit';
    if (!id || !folder) return;
    personaResolving = true;
    personaWithEtag(folder, id)
      .then(({ value }) => {
        if (generation !== personaDiscovery || personaId !== id) return;
        selectedPersonaDetail = value;
        effort = resolvedPersonaEffort(value);
        picked = null;
        highlighted = null;
        personaRows = syncResolvedPersonaRow(personaRows, value);
        revealHighlight();
      })
      .catch((error) => {
        if (generation === personaDiscovery)
          personaProblem = `Could not load prompt values: ${String((error as Error).message ?? error)}`;
      })
      .finally(() => {
        if (generation === personaDiscovery) personaResolving = false;
      });
  }

  const preset = $derived(fallback ? profileOf(fallback) : undefined);

  // The models of the latest sessions, then the default /model set.
  const lead = $derived.by(() => {
    const keys = new Set<string>();
    const rows: ModelRow[] = [];
    const add = (
      profile: string | null | undefined,
      model: string | null | undefined,
    ) => {
      const key = `${profile}/${model}`;
      if (!profile || !model || keys.has(key) || !profileOf(profile)) return;
      keys.add(key);
      rows.push(...rowsOf(profile, model));
    };
    for (const session of [...sessions.list].sort((a, b) =>
      (b.activity_at ?? '').localeCompare(a.activity_at ?? ''),
    )) {
      if (rows.length >= USED) break;
      add(session.provider_profile, session.model);
    }
    add(preset?.id, preset?.model);
    return rows;
  });
  const defaultKey = $derived(
    (personaModel
      ? everyModel.find((row) => `${row.profile}/${row.model}` === personaModel)
          ?.key
      : null) ?? (preset?.model ? `${preset.id}/${preset.model}` : null),
  );

  const modelRows = $derived(
    filter.trim()
      ? rank(everyModel, filter, (row) => [
          row.label,
          row.model,
          row.cyberAccess
            ? 'Daybreak Blue'
            : row.blueReason
              ? 'Daybreak Blue unverified'
              : 'Standard',
          row.profile,
        ])
      : [
          ...lead,
          ...everyModel.filter(
            (row) => !lead.some((first) => first.key === row.key),
          ),
        ],
  );
  const mhi = $derived(
    Math.max(
      0,
      modelRows.findIndex(
        (row) =>
          row.key === (highlighted ?? (filter.trim() ? null : defaultKey)),
      ),
    ),
  );
  const current = $derived(modelRows[mhi]);
  const lockedModel = $derived(
    picked ?? everyModel.find((row) => row.key === defaultKey) ?? modelRows[0],
  );

  const shownEffort = $derived(lockedModel ? effort : null);

  function lockModel(row: ModelRow | undefined) {
    if (!row || choiceLocked || personaBlocked) return;
    picked = row;
    highlighted = row.key;
    if (row.efforts)
      effort = startingEffort(
        effort,
        row.efforts,
        row.defaultEffort,
        row.defaultEffortSource,
        profileOf(row.profile)?.effort,
      );
    step = 2;
  }

  function pickEffort(next: string) {
    if (!lockedModel || choiceLocked || personaBlocked) return;
    picked = lockedModel;
    effort = next;
  }

  function modelKey(event: KeyboardEvent) {
    if (personaBlocked || choiceLocked) return;
    const move = moveOf(event);
    const profileEffort = lockedModel
      ? profileOf(lockedModel.profile)?.effort
      : null;
    const modelDefault = lockedModel?.defaultEffort;
    const efforts = effortChoices(
      lockedModel?.efforts ?? [],
      shownEffort,
      modelDefault,
      profileEffort,
    );
    if (move) {
      event.preventDefault();
      if (modelRows.length) {
        highlighted =
          modelRows[(mhi + move + modelRows.length) % modelRows.length].key;
        revealHighlight();
      }
    } else if (
      (event.key === 'ArrowLeft' || event.key === 'ArrowRight') &&
      !filter &&
      efforts.length
    ) {
      event.preventDefault();
      const at = efforts.indexOf(
        effectiveEffort(shownEffort, modelDefault, profileEffort) ?? 'inherit',
      );
      const next =
        (at < 0 ? efforts.length - 1 : at) +
        (event.key === 'ArrowRight' ? 1 : -1);
      effort = choiceForLevel(
        efforts[Math.max(0, Math.min(efforts.length - 1, next))],
        shownEffort,
        modelDefault,
        profileEffort,
      );
    } else if (event.key === 'Enter' && !event.isComposing) {
      event.preventDefault();
      lockModel(current);
    }
  }

  // the trail and the face

  const pickedEffort = $derived(picked ? effort : null);

  const FACES: Record<string, string> = {
    none: '(－ω－) zz',
    low: '(－ω－) zz',
    medium: '(・ω・)',
    high: '(•̀ω•́ )✧',
    xhigh: '(ﾉﾟДﾟ)ﾉ !!',
  };
  const face = $derived.by(() => {
    if (step === 2) return text.trim() ? 'φ(・ω・ )' : '(｀・ω・´)ゞ';
    if (step === 1) return FACES[effortTone(shownEffort) ?? ''] ?? '(・ω・)?';
    if (query && !folderRows.length && listing !== null) return '(・_・;)';
    if (parsed.kind === 'listing')
      return splitHost(parsed.dir)[0] ? '( ・ω・)ノ~' : '( •̀ω•́ )ゞ';
    return query ? '(・ω・ )?' : '( ˘ω˘ )';
  });

  function goto(card: number) {
    if (choiceLocked) return;
    step = card;
    setQuery('');
    filter = '';
    highlighted = picked?.key ?? null;
    revealHighlight();
  }

  function back() {
    if (starting) return;
    if (choiceLocked) return onclose();
    if (hostOpen) {
      hostOpen = false;
      return;
    }
    if (step > 0) step--;
    else if (query) setQuery('');
    else onclose();
  }

  // A first message on a profile whose sign-in breaks its provider's terms
  // waits behind the warning; edit goes back to the message.
  let warning = $state<LoginTerms | null>(null);
  void terms.refresh();

  function startWarned() {
    const seen = warning;
    warning = null;
    if (seen) void terms.dismiss(seen.id);
    void start(true);
  }

  async function start(warned = false) {
    if (!folder || !picked || starting || personaLoading || personaResolving)
      return;
    if (personaId && !selectedPersonaDetail) return;
    const owed = text.trim() && !warned ? terms.owed(picked.profile) : null;
    if (owed) {
      warning = owed;
      return;
    }
    starting = true;
    choiceLocked = true;
    startDetail = '';
    problem = '';
    try {
      made ??= await createSession(
        folder,
        {
          provider_profile: picked.profile,
          model: picked.model,
          effort: pickedEffort,
          cyber_access: picked.cyberAccess,
        },
        futureSessionId,
        selectedPersonaDetail
          ? promptsForPersona(selectedPersonaDetail)
          : undefined,
        selectedPersonaDetail?.name ?? null,
      );
      if (text.trim()) await sendMessage(made.id, sendId, text);
      await sessions.refresh();
      onclose();
      boards.openSession(made);
    } catch (error) {
      problem =
        "couldn't finish starting the session. try again, or close to choose another model or setup.";
      startDetail = String((error as Error).message ?? error);
      starting = false;
    }
  }

  function messageKey(event: KeyboardEvent) {
    if (
      event.key !== 'Enter' ||
      event.shiftKey ||
      event.isComposing ||
      stepAtKey !== 2 ||
      step !== 2
    )
      return;
    if (event.target instanceof HTMLButtonElement) return;
    event.preventDefault();
    start();
  }

  // The list scrolls under a fade while more rows wait below it; the
  // highlighted row is kept in view as the keys move it.
  let list = $state<HTMLElement>();
  let more = $state(false);
  const fade = () =>
    list && (more = list.scrollTop + list.clientHeight < list.scrollHeight - 1);

  function revealHighlight() {
    void tick().then(() => {
      list?.querySelector('.hi')?.scrollIntoView({ block: 'nearest' });
      fade();
    });
  }

  $effect(() => {
    void [folderRows, modelRows, step];
    fade();
  });

  function focusOnMount(field: HTMLInputElement | HTMLTextAreaElement) {
    field.focus();
    field.setSelectionRange(field.value.length, field.value.length);
  }

  const startName = $derived(
    recent[0] ? nameOf(recent[0].location) : 'a folder',
  );
  const folderHost = $derived(folder ? splitHost(folder)[0] : null);
</script>

<dialog
  bind:this={dialog}
  {onclose}
  oncancel={(event) => (event.preventDefault(), back())}
  onclick={(event) => event.target === dialog && onclose()}
  onkeydowncapture={() => (stepAtKey = step)}
  onkeydown={messageKey}
  aria-label="new session"
>
  <div class="sheet">
    <div class="head">
      <div class="trail">
        <span class="bit where">
          {#if folder}
            <span class="fixed">in</span>
            <button
              type="button"
              class="pick"
              disabled={choiceLocked}
              onclick={() => goto(0)}
            >
              <span class="u">
                {nameOf(folder)}{folderHost
                  ? ` on ${bareHost(folderHost)}`
                  : ''}
              </span>
            </button>
          {:else}
            <span class="now">in …</span>
          {/if}
        </span>
        {#if step >= 1 || picked}
          <span class="bit using">
            {#if picked}
              <span class="fixed">using</span>
              <button
                type="button"
                class="pick"
                disabled={choiceLocked}
                onclick={() => goto(1)}
              >
                <span class="u">
                  {modelName({
                    id: picked.model,
                    label: picked.label,
                  })}{picked.cyberAccess ? ' · Daybreak Blue' : ''}
                </span>
              </button>
              <span inert={choiceLocked}>
                <EffortBar
                  efforts={picked.efforts ?? []}
                  value={pickedEffort}
                  defaultEffort={picked.defaultEffort}
                  defaultEffortSource={picked.defaultEffortSource}
                  profileEffort={profileOf(picked.profile)?.effort}
                  profileName={picked.profile}
                  onpick={pickEffort}
                />
              </span>
            {:else}
              <span class="now">using …</span>
            {/if}
          </span>
        {/if}
        {#if step >= 2}
          <span class="bit fixed end">
            ,<button type="button" class="start" onclick={() => start()}>
              <span class="u">start!</span><kbd>↵</kbd>
            </button>
          </span>
        {/if}
      </div>
      <span class="face" aria-hidden="true">{face}</span>
    </div>

    {#snippet question(card: number)}
      <span class="q">{QUESTIONS[card]}</span>
    {/snippet}

    {#if step === 0}
      <label class="ask">
        {@render question(0)}
        <span class="field">
          <span class="ghost" aria-hidden="true">{query}<i>{ghost}</i></span>
          <input
            value={query}
            oninput={(event) => setQuery(event.currentTarget.value)}
            onkeydown={whereKey}
            placeholder="{startName}, or a path"
            spellcheck="false"
            autocomplete="off"
            {@attach focusOnMount}
          />
          {#if parsed.kind !== 'listing'}
            <button
              type="button"
              class="aside"
              onpointerdown={(event) => event.preventDefault()}
              onclick={() => setQuery('~/')}
            >
              <svg
                viewBox="0 0 16 16"
                width="13"
                height="13"
                aria-hidden="true"
              >
                <path
                  d="M2.5 4.5a1 1 0 0 1 1-1h3l1.5 1.5h4.5a1 1 0 0 1 1 1v5.5a1 1 0 0 1-1 1h-9a1 1 0 0 1-1-1z"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="1.4"
                  stroke-linejoin="round"
                />
              </svg>browse
            </button>
          {:else if listing && !(listing instanceof Error) && listing.parent}
            <button
              type="button"
              class="aside"
              onpointerdown={(event) => event.preventDefault()}
              onclick={() => setQuery(`${typedOf(listing.parent!)}/`)}
              aria-label="up a folder"
              title="up a folder (⌫)"
            >
              <svg
                viewBox="0 0 16 16"
                width="15"
                height="13"
                aria-hidden="true"
              >
                <path
                  d="M5.5 3.5h7.5a1 1 0 0 1 1 1v7a1 1 0 0 1-1 1H5.5L1.75 8z"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="1.4"
                  stroke-linejoin="round"
                /><path
                  d="M7.5 6l4 4M11.5 6l-4 4"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="1.4"
                  stroke-linecap="round"
                />
              </svg>up
            </button>
          {/if}
        </span>
      </label>
      <div class="hosts">
        <button
          type="button"
          class="chip"
          class:active={!activeHost && !hostOpen}
          onclick={() => pickHost(null)}
        >
          local
        </button>
        {#each chipHosts as host (host)}
          <button
            type="button"
            class="chip"
            class:active={activeHost !== null &&
              bareKey(activeHost) === bareKey(host) &&
              !hostOpen}
            onclick={() => pickHost(host)}
          >
            <span class="dot" class:recent={recentBare.has(bareKey(host))}
            ></span>
            <span>{bareHost(host)}</span>
          </button>
        {/each}
        <span class="host-more" bind:this={hostWrap}>
          <button
            type="button"
            class="chip more"
            class:active={hostOpen}
            aria-label="more hosts"
            aria-expanded={hostOpen}
            onclick={() => {
              hostOpen = !hostOpen;
              hostQuery = '';
              hostHi = 0;
            }}
          >
            …
          </button>
          {#if hostOpen}
            <div
              class="host-menu nowheel holds-wheel"
              role="dialog"
              aria-label="choose a host"
              {@attach fitted(false)}
            >
              <label class="host-search">
                <input
                  bind:value={hostQuery}
                  oninput={() => (hostHi = 0)}
                  onkeydown={hostMenuKey}
                  placeholder="host or user@host"
                  aria-label="find a host"
                  aria-describedby="host-format"
                  spellcheck="false"
                  autocomplete="off"
                  {@attach focusOnMount}
                />
                <svg
                  class="prompt"
                  viewBox="0 0 16 16"
                  width="13"
                  height="13"
                  aria-hidden="true"
                >
                  <circle
                    cx="7"
                    cy="7"
                    r="4.5"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="1.5"
                  />
                  <path
                    d="M10.5 10.5L14 14"
                    stroke="currentColor"
                    stroke-width="1.5"
                    stroke-linecap="round"
                  />
                </svg>
              </label>
              <div class="host-list">
                {#each menuHosts as item, i (item)}
                  {@const adding = item.startsWith('+')}
                  <button
                    type="button"
                    class="host-row"
                    class:hi={i === hostHi}
                    onpointermove={() => (hostHi = i)}
                    onclick={() => pickHost(item)}
                  >
                    {#if adding}
                      <span class="plus">+</span>
                      <span class="name">{item.slice(1)}</span>
                    {:else}
                      <span
                        class="dot"
                        class:recent={recentBare.has(bareKey(item))}
                      ></span>
                      <span class="name">{bareHost(item)}</span>
                    {/if}
                  </button>
                {/each}
                <p id="host-format" class="host-empty">
                  use a host name or user@host
                </p>
              </div>
            </div>
          {/if}
        </span>
      </div>
      <div class="rows" class:more bind:this={list} onscroll={fade}>
        {#each folderRows as row, i (row.key)}
          <div
            class="row"
            class:hi={i === hi}
            role="presentation"
            onpointermove={() => (hi = i)}
          >
            <button
              type="button"
              class="pickrow"
              onpointerdown={(event) => event.preventDefault()}
              onclick={() => choose(row)}
            >
              <span class="name">{row.name}</span>
              {#if row.inside === false}
                <span class="here">{row.note}</span>
              {:else}
                <span class="note">{row.note}</span>
              {/if}
            </button>
            {#if row.inside}
              <button
                type="button"
                class="into"
                onpointerdown={(event) => event.preventDefault()}
                onclick={() => setQuery(`${row.complete}/`)}
                aria-label="open {row.name}"
                title="open (tab)"
              >
                ›
              </button>
            {:else if row.inside === false}
              <span class="into"></span>
            {/if}
          </div>
        {:else}
          <p class="empty" class:problem={listing instanceof Error}>
            {listing instanceof Error
              ? listing.message
              : listing === null
                ? 'looking…'
                : query
                  ? 'no matching folders'
                  : 'no folders to show. type a path.'}
          </p>
        {/each}
      </div>
    {:else if step === 1}
      {#if personaLoading}
        <p class="persona-choice" role="status">loading personas…</p>
      {:else if personaResolving}
        <p class="persona-choice" role="status">loading prompt definition…</p>
      {:else if personaRows.length}
        <label class="persona-choice">
          <span>persona</span>
          <select
            value={personaId}
            onchange={(event) => choosePersona(event.currentTarget.value)}
            aria-label="Choose a persona"
            disabled={choiceLocked}
          >
            <option value="">No persona</option>
            {#each personaRows as persona (`${persona.workspace}/${persona.id}`)}
              <option value={persona.id}>
                {persona.name} · {persona.workspace || 'global'}{persona.model
                  ? ` · ${persona.model}`
                  : ''}
              </option>
            {/each}
          </select>
        </label>
      {/if}
      <label class="ask">
        {@render question(1)}
        <span class="field">
          <input
            bind:value={filter}
            oninput={() => (highlighted = null)}
            onkeydown={modelKey}
            placeholder="{preset?.model ?? 'a model'}, or another"
            spellcheck="false"
            autocomplete="off"
            {@attach focusOnMount}
          />
        </span>
      </label>
      <div class="rows" class:more bind:this={list} onscroll={fade}>
        {#if !all.length}
          <div class="loading" role="status">
            <span class="spinner" aria-hidden="true"></span>
            <span>loading models…</span>
          </div>
        {:else}
          {#each modelRows as row, i (row.key)}
            <button
              type="button"
              class="row"
              class:hi={i === mhi}
              class:selected={picked?.key === row.key}
              disabled={personaBlocked || choiceLocked}
              class:reason={!!row.blueReason}
              title={[
                row.model,
                row.cyberAccess
                  ? 'Daybreak Blue for this account; never silently downgrades.'
                  : row.blueReason,
              ]
                .filter(Boolean)
                .join(' · ')}
              onpointermove={() => (highlighted = row.key)}
              onclick={() => lockModel(row)}
            >
              <span class="name">
                {modelName({
                  id: row.model,
                  label: row.label,
                })}{row.cyberAccess ? ' · Daybreak Blue' : ''}
              </span>
              <span class="note">{row.profile}</span>
              {#if row.blueReason}<span class="availability">
                  couldn't verify Daybreak Blue access. you can still choose
                  Standard. {row.blueReason}
                </span>{/if}
            </button>
          {:else}
            <p class="empty">no models match</p>
          {/each}
        {/if}
      </div>
      <div
        class="effort"
        class:bare={!lockedModel}
        inert={personaBlocked || choiceLocked}
      >
        {#if lockedModel}
          <EffortBar
            efforts={lockedModel.efforts ?? []}
            value={shownEffort}
            defaultEffort={lockedModel.defaultEffort}
            defaultEffortSource={lockedModel.defaultEffortSource}
            profileEffort={profileOf(lockedModel.profile)?.effort}
            profileName={lockedModel.profile}
            onpick={pickEffort}
          />
        {:else}
          <span class="none">Choose a model</span>
        {/if}
      </div>
    {:else}
      <label class="ask grow">
        {@render question(2)}
        <textarea
          bind:value={text}
          placeholder="write a first message or leave this empty"
          {@attach focusOnMount}></textarea>
      </label>
    {/if}
    {#if problem}<p class="problem" role="alert">
        {problem}{#if startDetail}<br />{startDetail}{/if}
      </p>{/if}
    {#if personaProblem}<p class="problem" role="alert">
        {personaProblem}
      </p>{/if}

    {#if starting}
      <div class="done">
        <b aria-hidden="true">ヽ(・∀・)ノ</b>
        <span>starting in {nameOf(folder ?? '')}…</span>
      </div>
    {/if}
  </div>
</dialog>

{#if warning}
  <TermsDialog
    terms={warning}
    title="first message"
    back="edit"
    proceed="send"
    once
    onback={() => (warning = null)}
    onproceed={startWarned}
  />
{/if}

<style>
  dialog {
    width: min(460px, calc(100vw - 24px));
    height: min(480px, calc(100dvh - 48px));
    padding: 0;
    overflow: hidden;
    color: var(--text);
    background: var(--surface);
    border: 0;
    border-radius: 14px;
    box-shadow: var(--shadow-raised);
  }
  dialog::backdrop {
    background: var(--scrim);
  }
  .sheet {
    position: relative;
    display: flex;
    flex-direction: column;
    height: 100%;
    padding: 0 16px 16px;
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  .head {
    display: flex;
    flex: none;
    align-items: center;
    gap: 10px;
    height: 42px;
    margin-bottom: 6px;
  }
  .face {
    flex: none;
    margin-left: auto;
    padding: 0 2px 0 12px;
    color: var(--accent);
    font: var(--weight-medium) calc(var(--type-lg) * var(--ui-scale))
      var(--face);
    white-space: nowrap;
  }

  .trail {
    display: flex;
    flex: 1;
    align-items: baseline;
    min-width: 0;
    color: var(--faint);
    font-size: calc(var(--type-md) * var(--ui-scale));
    line-height: 20px;
    white-space: nowrap;
  }
  .bit {
    display: flex;
    align-items: baseline;
    gap: 0.28em;
    min-width: 0;
    overflow: hidden;
    animation: arrive 0.3s ease;
  }
  .bit + .bit {
    margin-left: 0.28em;
  }
  .fixed {
    flex: none;
  }
  .bit + .end {
    margin-left: 0;
  }
  @keyframes arrive {
    from {
      opacity: 0;
    }
  }
  .now {
    color: var(--accent);
  }
  .trail button {
    min-width: 0;
    margin: 0;
    padding: 0 1px;
    color: var(--text);
    font: inherit;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .pick {
    display: inline-flex;
    align-items: baseline;
    overflow: hidden;
  }
  .where {
    flex-shrink: 0;
    max-width: 40%;
  }
  .using {
    flex-shrink: 4;
  }
  .u {
    min-width: 0;
    overflow: hidden;
    padding-bottom: 1px;
    text-overflow: ellipsis;
    background: linear-gradient(
        color-mix(in oklab, currentColor 28%, transparent),
        color-mix(in oklab, currentColor 28%, transparent)
      )
      0 100% / 100% 1.5px no-repeat;
  }
  .trail button:hover .u {
    background-image: linear-gradient(
      color-mix(in oklab, currentColor 60%, transparent),
      color-mix(in oklab, currentColor 60%, transparent)
    );
  }
  .trail .start {
    display: inline-flex;
    padding: 1px 4px;
    color: var(--accent);
    font-weight: var(--weight-strong);
    border-radius: 6px;
    transition: background-color 120ms ease;
  }
  .trail .start:hover {
    background: color-mix(in oklab, var(--accent) 12%, transparent);
  }
  kbd {
    display: inline-grid;
    place-items: center;
    min-width: 18px;
    height: 18px;
    align-self: center;
    margin-left: 5px;
    padding: 0 4px;
    color: var(--muted);
    font: var(--weight-strong) calc(var(--type-xs) * var(--ui-scale))
      var(--sans);
    background: var(--well);
    border-radius: 5px;
    box-shadow: inset 0 -1px 0 color-mix(in oklab, var(--text) 12%, transparent);
  }

  /* The question as a heading, and the field under it holding what you type. */
  .ask {
    display: flex;
    flex: none;
    flex-direction: column;
    margin-bottom: 8px;
  }
  .ask.grow {
    flex: 1;
    min-height: 0;
  }
  .q {
    margin: 2px 0 10px;
    color: var(--text);
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }

  .persona-choice {
    display: flex;
    align-items: center;
    gap: 8px;
    margin: -4px 0 8px;
    color: var(--muted);
    font-size: calc(12px * var(--ui-scale));
  }
  .persona-choice select {
    min-width: 0;
    max-width: 100%;
    padding: 5px 8px;
    color: var(--text);
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 7px;
  }
  .field {
    position: relative;
    display: block;
    height: calc(38px * var(--ui-scale));
    background: var(--field);
    border-radius: 12px;
    transition: box-shadow 120ms ease;
  }
  .field:focus-within,
  textarea:focus {
    box-shadow: 0 0 0 2px var(--focus-ring);
  }
  .field input,
  .ghost {
    position: absolute;
    inset: 0;
    padding: 0 12px;
    font: calc(var(--type-xl) * var(--ui-scale)) var(--sans);
  }
  .field input {
    width: 100%;
    padding-right: 104px;
    color: inherit;
    background: none;
    border: 0;
    outline: none;
  }
  .ghost {
    display: flex;
    align-items: center;
    overflow: hidden;
    color: transparent;
    white-space: pre;
    pointer-events: none;
  }
  .ghost i {
    color: var(--faint);
    font-style: normal;
  }
  textarea {
    flex: 1;
    padding: 10px 12px;
    color: inherit;
    font: calc(var(--type-lg) * var(--ui-scale)) / 1.55 var(--sans);
    background: var(--field);
    border: 0;
    border-radius: 12px;
    outline: none;
    resize: none;
    transition: box-shadow 120ms ease;
  }
  input::placeholder,
  textarea::placeholder {
    color: var(--faint);
  }

  .hosts {
    position: relative;
    display: flex;
    flex: none;
    flex-wrap: wrap;
    align-items: center;
    gap: 5px;
    margin-bottom: 6px;
  }
  .chip {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    height: calc(24px * var(--ui-scale));
    padding: 0 9px;
    color: var(--muted);
    font: var(--weight-medium) calc(var(--type-md) * var(--ui-scale))
      var(--sans);
    background: none;
    border: 1px solid color-mix(in oklab, var(--text) 10%, transparent);
    border-radius: 999px;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease,
      border-color 120ms ease;
  }
  .chip:hover {
    color: var(--text);
    border-color: color-mix(in oklab, var(--text) 20%, transparent);
  }
  .chip.active {
    color: var(--text);
    background: var(--field);
    border-color: color-mix(in oklab, var(--text) 22%, transparent);
  }
  .chip .dot,
  .host-row .dot {
    width: 6px;
    height: 6px;
    flex: none;
    background: var(--faint);
    border-radius: 50%;
    opacity: 0.55;
  }
  .chip .dot.recent,
  .host-row .dot.recent {
    background: var(--accent);
    opacity: 1;
  }
  .host-more {
    position: relative;
    display: inline-flex;
  }
  .host-menu {
    position: absolute;
    top: calc(100% + 5px);
    left: 0;
    z-index: 20;
    display: flex;
    flex-direction: column;
    width: min(210px, calc(100vw - 32px));
    max-height: 210px;
    padding: 5px;
    overflow: hidden;
    background: var(--well);
    border: 1px solid color-mix(in oklab, var(--text) 12%, transparent);
    border-radius: 10px;
    box-shadow: var(--shadow-raised);
  }
  .host-search {
    display: flex;
    align-items: center;
    gap: 6px;
    margin-bottom: 4px;
    padding: 5px 8px;
    background: var(--surface);
    border-radius: 7px;
  }
  .host-search .prompt,
  .host-row .plus {
    flex: none;
    color: var(--accent);
    font: var(--weight-strong) calc(var(--type-sm) * var(--ui-scale))
      var(--sans);
  }
  .host-search input {
    width: 100%;
    min-width: 0;
    padding: 0;
    color: var(--text);
    font: calc(var(--type-md) * var(--ui-scale)) var(--sans);
    background: none;
    border: 0;
    outline: none;
  }
  .host-list {
    display: flex;
    flex: 1;
    flex-direction: column;
    gap: 1px;
    min-height: 0;
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  .host-row {
    display: flex;
    align-items: center;
    gap: 7px;
    width: 100%;
    padding: 5px 8px;
    color: var(--text);
    font: calc(var(--type-md) * var(--ui-scale)) var(--sans);
    text-align: left;
    background: none;
    border: 0;
    border-radius: 6px;
    cursor: pointer;
  }
  .host-row.hi {
    background: var(--hover);
  }
  .host-empty {
    margin: 0;
    padding: 6px 8px;
    color: var(--faint);
    font: calc(var(--type-md) * var(--ui-scale)) var(--sans);
  }

  .rows {
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    scroll-padding-bottom: 28px;
  }

  .rows.more {
    mask-image: linear-gradient(to bottom, #000 calc(100% - 28px), transparent);
  }
  .row {
    display: flex;
    align-items: center;
    height: calc(31px * var(--ui-scale));
    border-radius: 10px;
  }
  .row.reason {
    height: auto;
    min-height: calc(31px * var(--ui-scale));
    flex-wrap: wrap;
    padding-block: 6px;
  }
  .availability {
    flex-basis: 100%;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    line-height: 1.4;
    white-space: normal;
  }

  .pickrow,
  button.row {
    display: flex;
    align-items: center;
    gap: 10px;
    min-width: 0;
    padding: 0 12px;
    color: var(--text);
    font: inherit;
    text-align: left;
    background: none;
    border: 0;
    cursor: pointer;
  }

  button.row {
    width: 100%;
  }

  .pickrow {
    flex: 1;
    height: 100%;
  }

  .into,
  .aside {
    flex: none;
    color: var(--muted);
    font: inherit;
    background: none;
    border: 0;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease;
  }

  .into {
    width: 28px;
    height: 24px;
    margin-right: 4px;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    border-radius: 7px;
    visibility: hidden;
  }

  .row.hi .into {
    visibility: visible;
  }

  .into:hover,
  .aside:hover {
    color: var(--text);
    background: var(--hover);
  }

  .aside {
    position: absolute;
    top: 50%;
    right: 6px;
    display: flex;
    align-items: center;
    gap: 5px;
    padding: 3px 9px;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    font-weight: var(--weight-medium);
    background: color-mix(in oklab, var(--text) 7%, transparent);
    border-radius: 8px;
    translate: 0 -50%;
  }

  .aside svg {
    color: var(--muted);
  }
  .row.hi {
    background: var(--hover);
  }
  button.row {
    position: relative;
  }
  button.row.selected {
    background: color-mix(in oklab, var(--accent) 15%, transparent);
  }
  button.row.selected::before {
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
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .note {
    flex: none;
    max-width: 50%;
    margin-left: auto;
    overflow: hidden;
    color: var(--faint);
    font-size: calc(var(--type-md) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .here {
    flex: none;
    padding: 1px 8px;
    color: color-mix(in oklab, var(--text) 75%, var(--muted));
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: color-mix(in oklab, var(--text) 11%, transparent);
    border-radius: 999px;
  }
  .loading {
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    gap: 10px;
    margin: auto 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .spinner {
    width: 16px;
    height: 16px;
    border: 1.8px solid color-mix(in oklab, var(--text) 16%, transparent);
    border-top-color: var(--accent);
    border-radius: 50%;
    animation: spin 680ms linear infinite;
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .spinner {
      animation: none;
    }
  }
  .empty {
    margin: 0;
    padding: 6px 12px;
    color: var(--faint);
  }
  .problem {
    margin: 0;
    color: var(--danger);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .sheet > .problem {
    position: absolute;
    right: 28px;
    bottom: 24px;
    left: 28px;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }

  .effort {
    display: flex;
    flex: none;
    margin-top: 6px;
    padding: 2.5px;
    background: var(--field);
    border-radius: 10px;
  }
  .effort.bare {
    background: none;
  }
  .none {
    flex: 1;
    padding: 3.5px;
    color: var(--faint);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    text-align: center;
  }

  .done {
    position: absolute;
    inset: 0;
    display: grid;
    place-items: center;
    align-content: center;
    gap: 6px;
    color: var(--muted);
    background: var(--surface);
    animation: arrive 0.3s ease;
  }
  .done b {
    color: var(--accent);
    font: var(--weight-medium) calc(var(--type-3xl) * var(--ui-scale))
      var(--face);
  }

  @media (max-width: 760px) {
    dialog {
      width: 100vw;
      max-width: 100vw;
      height: 100dvh;
      max-height: 100dvh;
      margin: 0;
      border-radius: 0;
    }
    .sheet {
      padding: 0 14px 14px;
    }
  }
</style>
