<script lang="ts">
  import { agentSignIn, type AgentDraft } from './agent';

  // The fields of a setup an external agent runs: how to start the agent and
  // what it falls back to. The parent owns saving; this only edits `draft`.
  let {
    draft = $bindable(),
    fallbacks,
  }: {
    draft: AgentDraft;
    /** The setups that can send the session's own requests, such as titles. */
    fallbacks: string[];
  } = $props();
</script>

<div class="agent">
  <label>
    <span>command <em>(the program and its arguments)</em></span><input
      bind:value={draft.command}
      spellcheck="false"
      placeholder="agy acp"
      required
    />
  </label>
  <div class="row">
    <label class="grow">
      <span>agent</span><select bind:value={draft.flavor}>
        <option value="antigravity">Antigravity CLI (agy)</option><option
          value=""
        >
          Another ACP agent
        </option>
      </select>
    </label>
    <label class="grow">
      <span>mode <em>(optional, such as plan)</em></span><input
        bind:value={draft.mode}
        spellcheck="false"
        placeholder="the agent's own"
      />
    </label>
  </div>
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
      models <em>(optional, listed until the agent reports its own)</em>
    </span><input
      bind:value={draft.models}
      spellcheck="false"
      placeholder="model ids, spaces between"
    />
  </label>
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
  <p class="hint">{agentSignIn}</p>
</div>

<style>
  .agent {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: 10px;
  }
  .row {
    display: flex;
    flex-wrap: wrap;
    gap: 10px;
  }
  .grow {
    flex: 1 1 220px;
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
