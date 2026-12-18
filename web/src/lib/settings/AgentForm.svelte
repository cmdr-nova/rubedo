<script lang="ts">
  import { agentEditing, agentSignIn, type AgentDraft } from './providers';

  // The fields of a setup an external agent runs: how to start the agent and
  // what it falls back to. The parent owns saving; this only edits `draft`.
  // `compact` is the connect flow: the command stays up front unless the
  // option already names one, and the rest waits behind a disclosure.
  let {
    draft = $bindable(),
    fallbacks,
    compact = false,
    presetCommand = false,
    editing = false,
  }: {
    draft: AgentDraft;
    /** The setups that can send the session's own requests, such as titles. */
    fallbacks: string[];
    compact?: boolean;
    /** The chosen option already names the command, such as `agy acp`. */
    presetCommand?: boolean;
    /** The setup is saved already, so saving asks the agent nothing. */
    editing?: boolean;
  } = $props();
</script>

{#snippet command()}
  <label>
    <span>command <em>(the program and its arguments)</em></span><input
      bind:value={draft.command}
      spellcheck="false"
      placeholder={compact && !presetCommand ? 'e.g. opencode acp' : 'agy acp'}
      required
    />
  </label>
{/snippet}

{#snippet rest()}
  <label>
    <span>agent</span><select bind:value={draft.flavor}>
      <option value="antigravity">Antigravity (agy)</option><option value="">
        Another ACP agent
      </option>
    </select>
  </label>
  <label>
    <span>
      environment <em>(optional, one per line)</em>
    </span><textarea
      bind:value={draft.environment}
      rows="2"
      spellcheck="false"
      placeholder={'KEY=value\nKEY=$VAR'}></textarea>
  </label>
  <p class="hint">
    <code>KEY=$VAR</code> reads VAR from the daemon's environment. Write a secret
    that way: a plain value is saved in config.json.
  </p>
  <label>
    <span>
      fallback <em>(writes titles and answers side questions)</em>
    </span><select bind:value={draft.fallback}>
      <option value="">none</option>
      {#if draft.fallback && !fallbacks.includes(draft.fallback)}<option
          value={draft.fallback}
        >
          {draft.fallback} (not a usable setup)
        </option>{/if}
      {#each fallbacks as name (name)}<option value={name}>
          {name}
        </option>{/each}
    </select>
  </label>
{/snippet}

<div class="agent">
  {#if compact}
    {#if presetCommand}
      <p class="lead">
        Runs turns through <code>{draft.command.trim() || 'agy acp'}</code>
        with its own sign-in and models. Next it is asked which models it has.
      </p>
    {:else}
      {@render command()}
      <p class="hint">
        The agent signs in by itself. Next it is asked which models it has.
      </p>
    {/if}
    <details class="tune">
      <summary>
        {presetCommand
          ? 'command, environment and fallback'
          : 'environment and fallback'}
      </summary>
      <div class="tune-body">
        {#if presetCommand}{@render command()}{/if}
        {@render rest()}
      </div>
    </details>
  {:else}
    {@render command()}
    {@render rest()}
    <p class="hint">{editing ? agentEditing : agentSignIn}</p>
  {/if}
</div>

<style>
  .agent {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: 10px;
  }
  .lead {
    color: var(--muted);
    line-height: 1.5;
  }
  .tune {
    border-top: 1px solid var(--selected);
    padding-top: 8px;
  }
  .tune summary {
    cursor: pointer;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    width: fit-content;
    padding: 2px 0;
  }
  .tune summary:hover {
    color: var(--text);
  }
  .tune summary:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
    border-radius: 4px;
  }
  .tune-body {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: 10px;
    padding-top: 10px;
  }
  code {
    font-family: var(--mono, ui-monospace, monospace);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    padding: 1px 4px;
    border-radius: 4px;
    background: var(--field);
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
  p {
    margin: 0;
  }
  .hint {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.45;
  }
  input,
  select,
  textarea {
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 10px;
    min-width: 0;
  }
  textarea {
    font-family: var(--mono, ui-monospace, monospace);
    resize: vertical;
  }
  input:focus-visible,
  select:focus-visible,
  textarea:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  @media (max-width: 760px) {
    input,
    select,
    textarea {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
