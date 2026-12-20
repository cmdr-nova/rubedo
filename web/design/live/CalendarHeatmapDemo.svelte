<script lang="ts">
  import CalendarHeatmap from '../../src/lib/ui/parts/CalendarHeatmap.svelte';
  import { stats } from '../fixtures/stats';
</script>

<div class="frame">
  <CalendarHeatmap
    days={stats.days.map((day) => ({ date: day.date, value: day.turns }))}
    from="2026-01-01"
    to="2026-12-20"
    label="turns per day"
    describe={(date, value) => `${date}: ${value.toLocaleString()} turns`}
  />
</div>

<style>
  .frame {
    width: min(820px, 100%);
  }
</style>
