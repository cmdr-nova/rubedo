<script lang="ts">
  import SettingsEmpty from './SettingsEmpty.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import {
    allowDiscordUser,
    ApiError,
    createDiscordBot,
    deleteDiscordBot,
    discordDMs,
    discordGuilds,
    dismissDiscordRequest,
    editDiscordBot,
    listDiscordBots,
    listSessions,
    removeDiscordUser,
    setDiscordChannel,
    type DiscordBot,
    type DiscordChannel,
    type DiscordDelivery,
    type DiscordDMs,
    type DiscordGuild,
    type Session,
  } from '../api';
  import {
    followEdit,
    openEdit,
    refuse,
    sequence,
    submission,
    type DiscordEdit,
  } from './discord-edit';

  // The TUI's /discord: one bot per session, which brings the channels and
  // DMs it is allowed into that session. Served by the discord extension; a
  // 404 means it is off. A token goes in and never comes back.
  let {
    active = true,
    onopen,
  }: { active?: boolean; onopen?: (section: 'extensions') => void } = $props();

  const deliveries: { value: DiscordDelivery; label: string }[] = [
    { value: 'off', label: 'ignored' },
    { value: 'turn', label: 'after the turn' },
    { value: 'tool', label: 'interrupts the turn' },
  ];

  let bots = $state.raw<DiscordBot[]>([]);
  let sessions = $state.raw<Session[]>([]);
  let loaded = $state(false);
  let off = $state(false);
  let problem = $state('');
  let busy = $state<string | null>(null);
  let creating = $state<{
    name: string;
    session: string;
    token: string;
    owner: string;
  } | null>(null);
  let editing = $state<DiscordEdit | null>(null);
  let removing = $state<string | null>(null);
  let open = $state<string | null>(null);
  let guilds = $state<DiscordGuild[] | 'loading' | string>('loading');
  let dms = $state<DiscordDMs | 'loading' | string>('loading');
  let adding = $state({ user: '', name: '' });
  let copied = $state('');
  // A read started before a newer one, or before a saved bot was shown, is
  // dropped when it lands.
  const reads = sequence();

  $effect(() => {
    if (active) load();
  });
  // A bot that is still connecting settles on its own; read again until it has.
  $effect(() => {
    if (
      !active ||
      !bots.some(
        (bot) => bot.state === 'connecting' || bot.state === 'reconnecting',
      )
    )
      return;
    const timer = setInterval(() => {
      if (!busy) load();
    }, 3000);
    return () => clearInterval(timer);
  });

  const message = (error: unknown) =>
    error instanceof Error ? error.message : String(error);
  const sessionName = (id: string) => {
    const session = sessions.find((item) => item.id === id);
    return session?.name || `session ${id.slice(0, 8)}`;
  };
  const free = $derived(
    sessions.filter(
      (session) => !bots.some((bot) => bot.session_id === session.id),
    ),
  );
  const fieldLabel = {
    name: 'name',
    owner: 'your Discord user ID',
    token: 'bot token',
  };
  const discordId = (value: string) => /^\d{15,22}$/.test(value.trim());
  // Any write to a bot changes its ETag, so its own controls wait for it.
  const writing = (bot: DiscordBot) =>
    busy === bot.id ||
    busy === `dm:${bot.id}` ||
    !!busy?.startsWith(`channel:${bot.id}:`);

  async function load() {
    const read = reads.start();
    try {
      const [list, roots] = await Promise.all([
        listDiscordBots(),
        listSessions().then((page) => page.items),
      ]);
      if (!reads.take(read)) return;
      bots = list;
      if (editing) {
        const refused = editing.rebase;
        editing = followEdit(editing, list);
        if (refused && editing?.conflicts.length)
          problem = `Also changed elsewhere: ${editing.conflicts.map((field) => fieldLabel[field]).join(', ')}. What you typed is kept; save again to replace it.`;
      }
      sessions = roots;
      off = false;
    } catch (error) {
      if (!reads.take(read)) return;
      if (error instanceof ApiError && error.status === 404) {
        off = true;
        bots = [];
      } else problem = message(error);
    } finally {
      loaded = true;
    }
  }

  // `form` is the edit form that saved; a refusal moves that form, if it is
  // still open, onto the bot as it is now.
  async function act(id: string, run: () => Promise<unknown>, form?: number) {
    busy = id;
    problem = '';
    try {
      await run();
      await load();
    } catch (error) {
      const stale = error instanceof ApiError && error.status === 412;
      const mine = stale && form !== undefined && editing?.form === form;
      if (stale) {
        reads.applied();
        if (form !== undefined) editing = refuse(editing, form);
      }
      problem = !stale
        ? message(error)
        : mine
          ? 'This bot changed elsewhere; nothing was overwritten. Check the form and save again.'
          : 'This bot changed elsewhere; it now shows as it is. Nothing was overwritten.';
      await load();
    } finally {
      busy = null;
    }
  }

  // The bot a PATCH answered with shows at once, ahead of the reload.
  function show(saved: DiscordBot) {
    bots = bots.map((item) => (item.id === saved.id ? saved : item));
    reads.applied();
  }

  const toggle = (bot: DiscordBot) =>
    act(bot.id, async () =>
      show(await editDiscordBot(bot.id, bot.etag, { enabled: !bot.enabled })),
    );

  function saveEdit(bot: DiscordBot) {
    if (!editing) return;
    const sent = submission(editing);
    if (!sent) {
      editing = null;
      return;
    }
    const form = editing.form;
    return act(
      bot.id,
      async () => {
        show(await editDiscordBot(bot.id, sent.etag, sent.patch));
        if (editing?.form === form) editing = null;
      },
      form,
    );
  }

  const remove = (bot: DiscordBot) =>
    act(bot.id, async () => {
      await deleteDiscordBot(bot.id, bot.etag);
      removing = null;
      if (open === bot.id) open = null;
    });

  async function create() {
    if (!creating) return;
    const { name, session, token, owner } = creating;
    busy = 'new';
    problem = '';
    try {
      await createDiscordBot({
        name: name.trim(),
        session_id: session,
        token: token.trim(),
        owner_id: owner.trim(),
      });
      creating = null;
      await load();
    } catch (error) {
      problem = message(error);
    } finally {
      busy = null;
    }
  }

  async function expand(bot: DiscordBot) {
    if (open === bot.id) {
      open = null;
      return;
    }
    open = bot.id;
    guilds = 'loading';
    dms = 'loading';
    await Promise.all([readGuilds(bot), readDMs(bot)]);
  }

  async function readGuilds(bot: DiscordBot) {
    try {
      const list = await discordGuilds(bot.id);
      if (open === bot.id) guilds = list;
    } catch (error) {
      if (open !== bot.id) return;
      guilds =
        error instanceof ApiError && error.status === 503
          ? 'The bot has to be online to list its servers and channels.'
          : message(error);
    }
  }

  async function readDMs(bot: DiscordBot) {
    try {
      const value = await discordDMs(bot.id);
      if (open === bot.id) dms = value;
    } catch (error) {
      if (open === bot.id) dms = message(error);
    }
  }

  async function channel(
    bot: DiscordBot,
    guild: DiscordGuild,
    item: DiscordChannel,
    delivery: DiscordDelivery,
    mentions: boolean,
  ) {
    busy = `channel:${bot.id}:${item.id}`;
    problem = '';
    try {
      await setDiscordChannel(bot.id, guild, item, delivery, mentions);
      // A channel change is a configuration write and so moves the bot's
      // ETag, which its next edit needs.
      await Promise.all([readGuilds(bot), load()]);
    } catch (error) {
      problem = message(error);
    } finally {
      busy = null;
    }
  }

  async function dm(bot: DiscordBot, run: () => Promise<unknown>) {
    busy = `dm:${bot.id}`;
    problem = '';
    try {
      await run();
      await Promise.all([readDMs(bot), load()]);
    } catch (error) {
      problem = message(error);
    } finally {
      busy = null;
    }
  }

  async function copy(text: string, what: string) {
    try {
      await navigator.clipboard.writeText(text);
      copied = what;
      setTimeout(() => {
        if (copied === what) copied = '';
      }, 1500);
    } catch {
      problem = "couldn't copy. select and copy the text yourself.";
    }
  }

  // Text channels and announcement/forum ones sort under their category.
  const textual = (item: DiscordChannel) =>
    item.type !== 4 && item.type !== 2 && item.type !== 13;
  const stateLabel: Record<DiscordBot['state'], string> = {
    disabled: 'off',
    connecting: 'connecting',
    online: 'online',
    reconnecting: 'reconnecting',
    failed: 'failed',
  };
</script>

<SettingsPane>
  {#if problem}<div class="banner bad" role="alert">{problem}</div>{/if}

  {#if !loaded}<p class="muted">Loading bots…</p>
  {:else if off}
    <SettingsEmpty
      title="Discord is off"
      description="Turn on the Discord extension to connect a bot."
      action="open extensions"
      onclick={onopen && (() => onopen('extensions'))}
    />
  {:else}
    <ul class="cards">
      {#each bots as bot (bot.id)}
        <li class="card" aria-label={`Bot ${bot.name}`}>
          <div class="head">
            <strong>{bot.name}</strong>
            {#if bot.user}<span class="faint">@{bot.user.username}</span>{/if}
            <span class="state" data-state={bot.state}>
              {stateLabel[bot.state]}
            </span>
            <button
              class="toggle"
              class:enabled={bot.enabled}
              aria-pressed={bot.enabled}
              aria-label={`${bot.enabled ? 'Turn off' : 'Turn on'} ${bot.name}`}
              disabled={writing(bot)}
              onclick={() => toggle(bot)}
            >
              {bot.enabled ? 'on' : 'off'}
            </button>
          </div>
          <p class="sub">
            in {sessionName(bot.session_id)} · {bot.channels} channel{bot.channels ===
            1
              ? ''
              : 's'} · {bot.allowed} allowed{bot.requests
              ? ` · ${bot.requests} asking to DM`
              : ''}
          </p>
          {#if bot.detail}<p class="sub" class:warn={bot.state === 'failed'}>
              {bot.detail}
            </p>{/if}
          {#if bot.invite_url}<div class="inline">
              <code class="grow url">{bot.invite_url}</code><button
                onclick={() => copy(bot.invite_url!, bot.id)}
              >
                {copied === bot.id ? 'copied' : 'copy invite'}
              </button>
            </div>{/if}

          {#if editing?.id === bot.id}
            <!-- svelte-ignore a11y_no_noninteractive_element_interactions (Escape cancels the edit whose field has focus) -->
            <form
              class="grid"
              onsubmit={(event) => {
                event.preventDefault();
                saveEdit(bot);
              }}
              onkeydown={(event) => {
                if (event.key !== 'Escape') return;
                event.stopPropagation();
                editing = null;
              }}
            >
              <label>
                <span>
                  name{#if editing.conflicts.includes('name')}{' '}<em>
                      (also changed elsewhere)
                    </em>{/if}
                </span><input bind:value={editing.name} maxlength="64" />
              </label>
              <label>
                <span>
                  your Discord user ID{#if editing.conflicts.includes('owner')}{' '}<em>
                      (also changed elsewhere)
                    </em>{/if}
                </span><input
                  bind:value={editing.owner}
                  inputmode="numeric"
                  spellcheck="false"
                />
              </label>
              <label>
                <span>
                  new token <em>(leave empty to keep the current one)</em>
                </span><input
                  type="password"
                  bind:value={editing.token}
                  autocomplete="off"
                  spellcheck="false"
                />
              </label>
              <div class="actions">
                <button
                  class="primary"
                  type="submit"
                  disabled={writing(bot) ||
                    !editing.name.trim() ||
                    !discordId(editing.owner)}
                >
                  save
                </button><button type="button" onclick={() => (editing = null)}>
                  cancel
                </button>
              </div>
            </form>
          {:else if removing === bot.id}
            <div class="confirm" role="group" aria-label="Confirm deletion">
              <span>
                delete {bot.name} and its channel and DM settings?
              </span><button
                class="danger"
                disabled={writing(bot)}
                onclick={() => remove(bot)}
              >
                delete
              </button><button onclick={() => (removing = null)}>keep</button>
            </div>
          {:else}
            <div class="actions">
              <button
                onclick={() => expand(bot)}
                aria-expanded={open === bot.id}
              >
                {open === bot.id ? 'hide channels and DMs' : 'Channels and DMs'}
              </button>
              <button
                onclick={() => {
                  editing = openEdit(bot);
                  removing = null;
                }}
              >
                edit
              </button>
              <button
                onclick={() => {
                  removing = bot.id;
                  editing = null;
                }}
              >
                delete
              </button>
            </div>
          {/if}

          {#if open === bot.id}
            <div class="detail">
              <h4>channels</h4>
              {#if guilds === 'loading'}<p class="sub">Asking Discord…</p>
              {:else if typeof guilds === 'string'}<p class="sub">{guilds}</p>
              {:else if !guilds.length}<p class="sub">
                  The bot isn't in any server yet. Invite it with the link
                  above.
                </p>
              {:else}
                {#each guilds as guild (guild.id)}
                  <div class="guild">
                    <p class="guild-name">{guild.name}</p>
                    <ul class="channels">
                      {#each guild.channels
                        .filter(textual)
                        .sort((a, b) => a.position - b.position) as item (item.id)}
                        <li class:quiet={item.delivery === 'off'}>
                          <span class="channel">#{item.name}</span>
                          <select
                            aria-label={`How #${item.name} reaches the session`}
                            value={item.delivery}
                            disabled={busy === `channel:${bot.id}:${item.id}`}
                            onchange={(event) =>
                              channel(
                                bot,
                                guild,
                                item,
                                event.currentTarget.value as DiscordDelivery,
                                item.mentions_only,
                              )}
                          >
                            {#each deliveries as option (option.value)}<option
                                value={option.value}
                              >
                                {option.label}
                              </option>{/each}
                          </select>
                          <label class="switch">
                            <input
                              type="checkbox"
                              checked={item.mentions_only}
                              disabled={item.delivery === 'off' ||
                                busy === `channel:${bot.id}:${item.id}`}
                              onchange={(event) =>
                                channel(
                                  bot,
                                  guild,
                                  item,
                                  item.delivery,
                                  event.currentTarget.checked,
                                )}
                            /> mentions only
                          </label>
                        </li>
                      {/each}
                    </ul>
                  </div>
                {/each}
              {/if}

              <h4>direct messages</h4>
              {#if dms === 'loading'}<p class="sub">Loading…</p>
              {:else if typeof dms === 'string'}<p class="sub warn">{dms}</p>
              {:else}
                {@const list = dms}
                <p class="sub">
                  You ({list.owner.name ?? list.owner.user_id}) can always DM
                  the bot.
                </p>
                {#if list.requests.length}
                  <ul class="people">
                    {#each list.requests as request (request.user_id)}
                      <li>
                        <span>
                          <strong>{request.username}</strong> asked {request.count >
                          1
                            ? `${request.count} times`
                            : 'once'}:
                          <span class="faint">“{request.preview}”</span>
                        </span>
                        <span class="actions">
                          <button
                            disabled={busy === `dm:${bot.id}`}
                            onclick={() =>
                              dm(bot, () =>
                                allowDiscordUser(
                                  bot.id,
                                  request.user_id,
                                  request.username,
                                ),
                              )}
                          >
                            allow
                          </button><button
                            disabled={busy === `dm:${bot.id}`}
                            onclick={() =>
                              dm(bot, () =>
                                dismissDiscordRequest(bot.id, request.user_id),
                              )}
                          >
                            dismiss
                          </button>
                        </span>
                      </li>
                    {/each}
                  </ul>
                {/if}
                {#if list.allowed.length}
                  <ul class="people">
                    {#each list.allowed as person (person.user_id)}
                      <li>
                        <span>
                          {person.name ?? person.user_id}{#if person.name}<span
                              class="faint"
                            >
                              {` · ${person.user_id}`}
                            </span>{/if}
                        </span><button
                          disabled={busy === `dm:${bot.id}`}
                          onclick={() =>
                            dm(bot, () =>
                              removeDiscordUser(bot.id, person.user_id),
                            )}
                        >
                          remove
                        </button>
                      </li>
                    {/each}
                  </ul>
                {:else}<p class="sub faint">Nobody else may DM it yet.</p>{/if}
                <form
                  class="inline"
                  onsubmit={(event) => {
                    event.preventDefault();
                    const { user, name } = adding;
                    dm(bot, async () => {
                      await allowDiscordUser(
                        bot.id,
                        user.trim(),
                        name.trim() || null,
                      );
                      adding = { user: '', name: '' };
                    });
                  }}
                >
                  <label class="grow">
                    <span>allow someone by user ID</span><input
                      bind:value={adding.user}
                      inputmode="numeric"
                      spellcheck="false"
                      placeholder="e.g. 123456789012345678"
                    />
                  </label>
                  <label class="grow">
                    <span>name <em>(optional)</em></span><input
                      bind:value={adding.name}
                      maxlength="64"
                    />
                  </label>
                  <button
                    type="submit"
                    disabled={!discordId(adding.user) ||
                      busy === `dm:${bot.id}`}
                  >
                    allow
                  </button>
                </form>
              {/if}
            </div>
          {/if}
        </li>
      {:else}
        {#if !creating}<li><SettingsEmpty title="no bots yet" /></li>{/if}
      {/each}
    </ul>

    {#if creating}
      <form
        class="card grid"
        aria-label="New bot"
        onsubmit={(event) => {
          event.preventDefault();
          create();
        }}
      >
        <label>
          <span>name</span><input
            bind:value={creating.name}
            maxlength="64"
            placeholder="e.g. albedo"
          />
        </label>
        <label>
          <span>session it belongs to <em>(one bot per session)</em></span>
          <select bind:value={creating.session}>
            {#each free as session (session.id)}<option value={session.id}>
                {session.name || session.id.slice(0, 8)}
              </option>{/each}
          </select>
        </label>
        <label>
          <span>bot token</span><input
            type="password"
            bind:value={creating.token}
            autocomplete="off"
            spellcheck="false"
          />
        </label>
        <label>
          <span>
            your Discord user ID <em>
              (Developer Mode, then right-click yourself → Copy User ID)
            </em>
          </span><input
            bind:value={creating.owner}
            inputmode="numeric"
            spellcheck="false"
          />
        </label>
        <div class="actions">
          <button
            class="primary"
            type="submit"
            disabled={busy === 'new' ||
              !creating.name.trim() ||
              !creating.session ||
              !creating.token.trim() ||
              !discordId(creating.owner)}
          >
            {busy === 'new' ? 'adding…' : 'add bot'}
          </button><button type="button" onclick={() => (creating = null)}>
            cancel
          </button>
        </div>
      </form>
    {:else}
      <div class="actions">
        <button
          onclick={() => {
            creating = {
              name: '',
              session: free[0]?.id ?? '',
              token: '',
              owner: '',
            };
            problem = '';
          }}
          disabled={!free.length}
        >
          new bot
        </button>{#if !free.length && sessions.length}<span class="sub">
            Every session already has a bot.
          </span>{/if}
      </div>
    {/if}
  {/if}
</SettingsPane>

<style>
  p,
  h4 {
    margin: 0;
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  h4 {
    color: var(--muted);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-strong);
    margin-top: 4px;
  }
  .cards {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .card {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 12px 14px;
    border: 1px solid var(--selected);
    border-radius: 8px;
    background: var(--surface);
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .head {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 6px 8px;
  }
  .toggle {
    margin-left: auto;
    min-width: 42px;
    justify-content: center;
  }
  .toggle.enabled {
    color: var(--accent);
    background: var(--open-tint);
    border-color: transparent;
  }
  .state {
    padding: 1px 7px;
    border-radius: 999px;
    background: var(--field);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .state[data-state='online'] {
    color: var(--added);
  }
  .state[data-state='failed'] {
    color: var(--danger);
  }
  .sub {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .faint {
    color: var(--faint);
  }
  .warn {
    color: var(--danger);
  }
  code {
    font-family: var(--mono, ui-monospace, monospace);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: 5px;
    padding: 6px 8px;
    overflow-wrap: anywhere;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 6px;
  }
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: 8px;
  }
  .grow {
    flex: 1 1 200px;
    min-width: 0;
  }
  .grid {
    display: grid;
    gap: 10px;
  }
  .detail {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding-top: 8px;
    border-top: 1px solid var(--selected);
  }
  .guild {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }
  .guild-name {
    font-weight: var(--weight-strong);
  }
  .channels,
  .people {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 4px;
  }
  .channels li,
  .people li {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 6px 10px;
  }
  .channel {
    flex: 1 1 140px;
    min-width: 0;
  }
  .quiet .channel {
    color: var(--faint);
  }
  .people li {
    justify-content: space-between;
  }
  button,
  input,
  select {
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 10px;
    min-width: 0;
  }
  button {
    cursor: pointer;
    display: inline-flex;
    align-items: center;
  }
  button:disabled,
  input:disabled,
  select:disabled {
    opacity: 0.45;
    cursor: default;
  }
  button:focus-visible,
  input:focus-visible,
  select:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .primary {
    background: var(--accent);
    color: var(--surface);
    border-color: var(--accent);
  }
  .danger {
    color: var(--danger);
    border-color: var(--danger);
  }
  label {
    display: flex;
    flex-direction: column;
    gap: 4px;
    min-width: 0;
  }
  label > span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  label em {
    color: var(--faint);
    font-style: normal;
  }
  .switch {
    flex-direction: row;
    align-items: center;
    gap: 6px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .switch input {
    padding: 0;
  }
  .confirm {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
    color: var(--muted);
  }
  .banner {
    padding: 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
  }
  .bad {
    border-color: var(--danger);
  }
  @media (max-width: 760px) {
    input,
    select {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
