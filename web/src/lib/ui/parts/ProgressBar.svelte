<!--
  How far something long has got: a fill along a thin track. A null `value`
  means the end is not known yet, and a short stripe slides along instead,
  standing still with reduced motion.
-->
<script lang="ts">
  let {
    value,
    label,
    valuetext,
  }: {
    /** Done, from 0 to 1, or null when there is no total yet. */
    value: number | null;
    label: string;
    /** What a screen reader says for the value, such as "63%, reading history". */
    valuetext?: string;
  } = $props();

  const percent = $derived(
    value === null ? null : Math.round(Math.min(1, Math.max(0, value)) * 100),
  );
</script>

<div
  class="progress-bar"
  role="progressbar"
  aria-label={label}
  aria-valuemin={0}
  aria-valuemax={100}
  aria-valuenow={percent ?? undefined}
  aria-valuetext={valuetext}
>
  <span
    class="fill"
    class:unknown={percent === null}
    style:width={percent === null ? null : `${percent}%`}
  ></span>
</div>

<style>
  .progress-bar {
    position: relative;
    width: 100%;
    height: 6px;
    overflow: hidden;
    background: var(--field);
    border-radius: var(--r-full);
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--edge) 40%, transparent);
  }
  .fill {
    position: absolute;
    inset: 0 auto 0 0;
    background: var(--accent);
    border-radius: inherit;
    transition: width var(--dur-slow) var(--ease-out);
  }
  .fill.unknown {
    width: 30%;
    animation: slide 1.4s var(--ease-in-out) infinite;
  }
  @keyframes slide {
    from {
      translate: -100% 0;
    }
    to {
      translate: 340% 0;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .fill {
      transition: none;
    }
    .fill.unknown {
      width: 100%;
      opacity: 0.35;
      animation: none;
    }
  }
</style>
