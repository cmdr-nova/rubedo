<!-- The session rail, listing the guide daemon's sessions. -->
<script lang="ts">
  import Rail from '../../src/lib/Rail.svelte';
</script>

<div class="frame">
  <div class="rail"><Rail onnew={() => {}} /></div>
  <div class="board"></div>
</div>

<style>
  .frame {
    display: flex;
    width: min(620px, 100%);
    height: 440px;
    overflow: hidden;
    border-radius: var(--r-xl);
    box-shadow: inset 0 0 0 1px var(--line);
  }
  .rail {
    display: flex;
    flex-direction: column;
    width: 264px;
    background: var(--rail);
  }
  .board {
    flex: 1;
    background: var(--ground);
  }
</style>
