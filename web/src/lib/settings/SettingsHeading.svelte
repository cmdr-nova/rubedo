<script lang="ts">
  let {
    title,
    scope,
    description,
  }: { title: string; scope: string; description?: string } = $props();
</script>

<div class="section-heading">
  <div class="title-line">
    <h2>{title}</h2>
    <span>{scope}</span>
  </div>
  {#if description}<p>{description}</p>{/if}
</div>

<style>
  .section-heading {
    margin-bottom: 20px;
  }
  .title-line {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    justify-content: space-between;
    gap: 6px 12px;
  }
  h2 {
    margin: 0;
    color: var(--text);
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    line-height: 1.2;
    letter-spacing: -0.035em;
  }
  span {
    color: var(--muted);

    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  p {
    margin: 8px 0 0;
    max-width: 64ch;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
    line-height: 1.5;
  }
  @container settings (max-width: 420px) {
    .section-heading {
      margin-bottom: 14px;
      padding-bottom: 12px;
    }
  }
</style>
