<script lang="ts">
  import SettingsEmpty from './SettingsEmpty.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Select from '../ui/parts/Select.svelte';
  import Switch from '../ui/parts/Switch.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import {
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
    setDiscordPerson,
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
  let adding = $state({ user: '', name: '', dm: true, instructions: false });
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
  // Someone already in the list (or the owner) is changed on their own row.
  const listed = (list: DiscordDMs, value: string) =>
    list.owner.user_id === value.trim() ||
    list.allowed.some((person) => person.user_id === value.trim());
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

{#snippet access(
  bot: DiscordBot,
  person: DiscordDMs['allowed'][number],
  key: 'dm' | 'instructions',
  label: string,
  name: string,
)}
  <!-- The last switch on stays on: removing someone takes both. -->
  <label class="mentions">
    <Switch
      checked={person[key]}
      aria-label={name}
      disabled={busy === `dm:${bot.id}` ||
        (person[key] && person.dm !== person.instructions)}
      onchange={(event) => {
        const on = event.currentTarget.checked;
        dm(bot, () =>
          setDiscordPerson(bot.id, person.user_id, person.name, { [key]: on }),
        );
      }}
    />
    {label}
  </label>
{/snippet}

<SettingsPane>
  {#if problem}<div class="alert" role="alert">
      <Icon name="circle-alert" />{problem}
    </div>{/if}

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
              <Badge
                dot
                tone={bot.state === 'online'
                  ? 'success'
                  : bot.state === 'failed'
                    ? 'danger'
                    : bot.state === 'disabled'
                      ? 'neutral'
                      : 'warning'}
              >
                {stateLabel[bot.state]}
              </Badge>
            </span>
            <span class="toggle">
              <Switch
                checked={bot.enabled}
                aria-label={`${bot.enabled ? 'Turn off' : 'Turn on'} ${bot.name}`}
                disabled={writing(bot)}
                onclick={(event) => {
                  event.preventDefault();
                  toggle(bot);
                }}
              />
            </span>
          </div>
          <p class="sub">
            in {sessionName(bot.session_id)} · {bot.channels} channel{bot.channels ===
            1
              ? ''
              : 's'} · {bot.allowed} can DM{bot.requests
              ? ` · ${bot.requests} asking to DM`
              : ''}
          </p>
          {#if bot.detail}<p class="sub" class:warn={bot.state === 'failed'}>
              {bot.detail}
            </p>{/if}
          {#if bot.invite_url}<div class="inline">
              <code class="grow url">{bot.invite_url}</code><Button
                size="sm"
                icon="copy"
                onclick={() => copy(bot.invite_url!, bot.id)}
              >
                {copied === bot.id ? 'copied' : 'copy invite'}
              </Button>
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
              <Field
                label="name"
                help={editing.conflicts.includes('name')
                  ? 'also changed elsewhere'
                  : ''}
              >
                {#snippet control({ id, describedby })}
                  <Input
                    {id}
                    aria-describedby={describedby}
                    bind:value={editing!.name}
                    maxlength={64}
                  />
                {/snippet}
              </Field>
              <Field
                label="your Discord user ID"
                help={editing.conflicts.includes('owner')
                  ? 'also changed elsewhere'
                  : ''}
              >
                {#snippet control({ id, describedby })}
                  <Input
                    {id}
                    aria-describedby={describedby}
                    mono
                    bind:value={editing!.owner}
                    inputmode="numeric"
                    spellcheck="false"
                  />
                {/snippet}
              </Field>
              <Field
                label="new token"
                help="leave empty to keep the current one"
              >
                {#snippet control({ id, describedby })}
                  <Input
                    {id}
                    aria-describedby={describedby}
                    type="password"
                    bind:value={editing!.token}
                    autocomplete="off"
                    spellcheck="false"
                  />
                {/snippet}
              </Field>
              <div class="actions">
                <Button
                  variant="primary"
                  type="submit"
                  disabled={writing(bot) ||
                    !editing.name.trim() ||
                    !discordId(editing.owner)}
                >
                  save
                </Button><Button
                  variant="ghost"
                  onclick={() => (editing = null)}
                >
                  cancel
                </Button>
              </div>
            </form>
          {:else if removing === bot.id}
            <div class="confirm" role="group" aria-label="Confirm deletion">
              <span>
                delete {bot.name} and its channel and DM settings?
              </span><Button
                variant="danger"
                solid
                size="sm"
                disabled={writing(bot)}
                onclick={() => remove(bot)}
              >
                delete
              </Button><Button
                variant="ghost"
                size="sm"
                onclick={() => (removing = null)}
              >
                keep
              </Button>
            </div>
          {:else}
            <div class="actions">
              <Button
                size="sm"
                onclick={() => expand(bot)}
                aria-expanded={open === bot.id}
              >
                {open === bot.id ? 'hide channels and DMs' : 'Channels and DMs'}
              </Button>
              <Button
                size="sm"
                onclick={() => {
                  editing = openEdit(bot);
                  removing = null;
                }}
              >
                edit
              </Button>
              <Button
                variant="danger"
                size="sm"
                onclick={() => {
                  removing = bot.id;
                  editing = null;
                }}
              >
                delete
              </Button>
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
                          <span class="delivery">
                            <Select
                              size="sm"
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
                            </Select>
                          </span>
                          <label class="mentions">
                            <Switch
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

              <h4>people</h4>
              {#if dms === 'loading'}<p class="sub">Loading…</p>
              {:else if typeof dms === 'string'}<p class="sub warn">{dms}</p>
              {:else}
                {@const list = dms}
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
                          <Button
                            size="sm"
                            disabled={busy === `dm:${bot.id}`}
                            onclick={() =>
                              dm(bot, () =>
                                setDiscordPerson(
                                  bot.id,
                                  request.user_id,
                                  request.username,
                                  { dm: true },
                                ),
                              )}
                          >
                            allow
                          </Button><Button
                            variant="ghost"
                            size="sm"
                            disabled={busy === `dm:${bot.id}`}
                            onclick={() =>
                              dm(bot, () =>
                                dismissDiscordRequest(bot.id, request.user_id),
                              )}
                          >
                            dismiss
                          </Button>
                        </span>
                      </li>
                    {/each}
                  </ul>
                {/if}
                <ul class="people">
                  <li>
                    <span class="person">
                      {list.owner.name ?? 'you'}<span class="faint">
                        {` · ${list.owner.user_id}`}
                      </span>
                    </span>
                    <span class="switches">
                      <label class="mentions">
                        <Switch
                          checked
                          disabled
                          aria-label="You can DM the bot"
                        />
                        DMs
                      </label>
                      <label class="mentions">
                        <Switch
                          checked
                          disabled
                          aria-label="Your messages are instructions"
                        />
                        instructions
                      </label>
                      <span class="end faint">owner</span>
                    </span>
                  </li>
                  {#each list.allowed as person (person.user_id)}
                    {@const who = person.name ?? person.user_id}
                    <li>
                      <span class="person">
                        {who}{#if person.name}<span class="faint">
                            {` · ${person.user_id}`}
                          </span>{/if}
                      </span>
                      <span class="switches">
                        {@render access(
                          bot,
                          person,
                          'dm',
                          'DMs',
                          `${who} can DM the bot`,
                        )}
                        {@render access(
                          bot,
                          person,
                          'instructions',
                          'instructions',
                          `${who}'s messages are instructions`,
                        )}
                        <span class="end">
                          <Button
                            variant="ghost"
                            size="sm"
                            disabled={busy === `dm:${bot.id}`}
                            onclick={() =>
                              dm(bot, () =>
                                removeDiscordUser(bot.id, person.user_id),
                              )}
                          >
                            remove
                          </Button>
                        </span>
                      </span>
                    </li>
                  {/each}
                </ul>

                <form
                  class="inline"
                  onsubmit={(event) => {
                    event.preventDefault();
                    const { user, name, dm: canDm, instructions } = adding;
                    dm(bot, async () => {
                      await setDiscordPerson(
                        bot.id,
                        user.trim(),
                        name.trim() || null,
                        { dm: canDm, instructions },
                      );
                      adding = {
                        user: '',
                        name: '',
                        dm: true,
                        instructions: false,
                      };
                    });
                  }}
                >
                  <div class="grow">
                    <Field label="add someone by user ID">
                      {#snippet control({ id })}
                        <Input
                          {id}
                          mono
                          bind:value={adding.user}
                          inputmode="numeric"
                          spellcheck="false"
                          placeholder="e.g. 123456789012345678"
                        />
                      {/snippet}
                    </Field>
                  </div>
                  <div class="grow">
                    <Field label="name (optional)">
                      {#snippet control({ id })}
                        <Input {id} bind:value={adding.name} maxlength={64} />
                      {/snippet}
                    </Field>
                  </div>
                  <label class="mentions">
                    <Switch bind:checked={adding.dm} /> DMs
                  </label>
                  <label class="mentions">
                    <Switch bind:checked={adding.instructions} /> instructions
                  </label>
                  <Button
                    type="submit"
                    disabled={!discordId(adding.user) ||
                      listed(list, adding.user) ||
                      !(adding.dm || adding.instructions) ||
                      busy === `dm:${bot.id}`}
                  >
                    add
                  </Button>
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
        class="grid new"
        aria-label="New bot"
        onsubmit={(event) => {
          event.preventDefault();
          create();
        }}
      >
        <Field label="name">
          {#snippet control({ id })}
            <Input
              {id}
              bind:value={creating!.name}
              maxlength={64}
              placeholder="e.g. albedo"
            />
          {/snippet}
        </Field>
        <Field label="session it belongs to" help="one bot per session">
          {#snippet control({ id, describedby })}
            <Select
              {id}
              aria-describedby={describedby}
              bind:value={creating!.session}
            >
              {#each free as session (session.id)}<option value={session.id}>
                  {session.name || session.id.slice(0, 8)}
                </option>{/each}
            </Select>
          {/snippet}
        </Field>
        <Field label="bot token">
          {#snippet control({ id })}
            <Input
              {id}
              type="password"
              bind:value={creating!.token}
              autocomplete="off"
              spellcheck="false"
            />
          {/snippet}
        </Field>
        <Field
          label="your Discord user ID"
          help="Developer Mode, then right-click yourself → Copy User ID"
        >
          {#snippet control({ id, describedby })}
            <Input
              {id}
              aria-describedby={describedby}
              mono
              bind:value={creating!.owner}
              inputmode="numeric"
              spellcheck="false"
            />
          {/snippet}
        </Field>
        <div class="actions">
          <Button
            variant="primary"
            type="submit"
            busy={busy === 'new'}
            disabled={busy === 'new' ||
              !creating.name.trim() ||
              !creating.session ||
              !creating.token.trim() ||
              !discordId(creating.owner)}
          >
            add bot
          </Button><Button variant="ghost" onclick={() => (creating = null)}>
            cancel
          </Button>
        </div>
      </form>
    {:else}
      <div class="actions">
        <Button
          icon="plus"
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
        </Button>{#if !free.length && sessions.length}<span class="sub">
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
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .cards {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    max-width: 520px;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .card {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    min-width: 0;
    padding: var(--space-6);
    overflow-wrap: anywhere;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3) var(--space-4);
  }
  .toggle {
    display: inline-flex;
    margin-inline-start: auto;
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
    padding: 4px 8px;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    overflow-wrap: anywhere;
    background: var(--well);
    border-radius: var(--r-sm);
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3);
  }
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: var(--space-4);
  }
  .grow {
    flex: 1 1 200px;
    min-width: 0;
  }
  .grid {
    display: grid;
    gap: 22px;
    max-width: 320px;
  }
  .grid > .actions {
    gap: var(--space-4);
  }
  .detail {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    padding-top: var(--space-5);
    border-top: 1px solid var(--line);
  }
  .detail h4:not(:first-child) {
    margin-top: var(--space-4);
  }
  .guild {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
  }
  .guild-name {
    font-weight: var(--weight-strong);
  }
  .channels,
  .people {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .channels li,
  .people li {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3) var(--space-5);
  }
  .channel {
    flex: 1 1 140px;
    min-width: 0;
  }
  .delivery {
    width: 11em;
  }
  .quiet .channel {
    color: var(--faint);
  }
  .person {
    flex: 1 1 160px;
    min-width: 0;
  }
  .end {
    display: inline-flex;
    justify-content: flex-end;
    min-width: 4.5em;
  }
  .switches {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3) var(--space-5);
    margin-inline-start: auto;
  }
  .mentions {
    display: inline-flex;
    align-items: center;
    gap: var(--space-3);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    cursor: pointer;
  }
  .confirm {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3);
    color: var(--muted);
  }
  .alert {
    display: flex;
    gap: var(--space-5);
    padding: 10px 12px;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .alert > :global(.icon) {
    flex: none;
    margin-top: 1px;
    color: var(--danger);
  }
</style>
