<script lang="ts">
  import { effortTone } from './context';

  // Segmented reasoning-effort toggle shared by the model selector footer and
  // the undocked context window.
  let {
    efforts,
    value,
    onpick,
  }: {
    efforts: string[];
    value: string | null;
    onpick: (effort: string) => void;
  } = $props();
</script>

<div class="efforts" role="radiogroup" aria-label="effort">
  {#each efforts as id (id)}
    <button
      type="button"
      role="radio"
      class="tone-{effortTone(id) ?? 'medium'}"
      aria-checked={value === id}
      onclick={() => onpick(id)}>{id}</button
    >
  {/each}
</div>

<style>
  .efforts {
    display: flex;
    flex: 1;
    align-items: center;
    gap: 3px;
    padding: 2.5px;
    background: var(--surface);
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
    transition:
      background-color 120ms ease,
      color 120ms ease;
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
    background: color-mix(
      in oklab,
      var(--tone) var(--pill-mix),
      var(--surface)
    );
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
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--tone) 38%, transparent);
  }
  .efforts button.tone-xhigh[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.93 calc(c * 1.75) calc(h + 26));
    --pill-mix: 38%;
    box-shadow:
      inset 0 0 0 1.5px color-mix(in oklab, var(--tone) 68%, transparent),
      0 0 10px color-mix(in oklab, var(--tone) 22%, transparent);
  }
  :global(:root[data-albedo-theme='light'])
    .efforts
    button.tone-low[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.58 calc(c * 0.7) calc(h - 10));
  }
  :global(:root[data-albedo-theme='light'])
    .efforts
    button.tone-medium[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.5 calc(c * 1.05) h);
  }
  :global(:root[data-albedo-theme='light'])
    .efforts
    button.tone-high[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.43 calc(c * 1.35) calc(h + 12));
  }
  :global(:root[data-albedo-theme='light'])
    .efforts
    button.tone-xhigh[aria-checked='true'] {
    --tone: oklch(from var(--accent) 0.36 calc(c * 1.6) calc(h + 22));
  }
</style>
