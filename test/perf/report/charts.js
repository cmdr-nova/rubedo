"use strict";
(() => {
  const source = document.getElementById("trends");
  if (!source || !window.echarts) return;
  const style = getComputedStyle(document.documentElement);
  const color = (name) => style.getPropertyValue(name).trim();
  const charts = Object.entries(JSON.parse(source.textContent)).map(
    ([id, data]) => {
      const chart = echarts.init(document.getElementById(id), null, {
        renderer: "svg",
      });
      chart.setOption({
        animation: false,
        color: [color("--accent"), color("--danger")],
        textStyle: { color: color("--muted"), fontFamily: "monospace" },
        tooltip: {
          trigger: "axis",
          valueFormatter: (v) =>
            v == null ? "unavailable" : `${v.toLocaleString()} bytes`,
        },
        legend: {
          data: ["measured", "budget"],
          bottom: 0,
          textStyle: { color: color("--muted") },
        },
        grid: { left: 8, right: 12, top: 20, bottom: 56, containLabel: true },
        xAxis: {
          type: "category",
          data: data.labels,
          axisLabel: { hideOverlap: true },
        },
        yAxis: {
          type: "value",
          min: ({ min }) => Math.min(0, min),
          axisLabel: {
            formatter: (v) =>
              v >= 1048576 ? `${(v / 1048576).toFixed(1)} MiB` : `${v} B`,
          },
        },
        series: [
          {
            name: "measured",
            type: "line",
            data: data.values,
            symbolSize: 5,
            connectNulls: false,
          },
          {
            name: "budget",
            type: "line",
            data: data.budgets,
            symbol: "none",
            lineStyle: { type: "dashed", width: 1 },
            connectNulls: false,
          },
        ],
      });
      return chart;
    },
  );
  window.addEventListener("resize", () =>
    charts.forEach((chart) => chart.resize()),
  );
})();
