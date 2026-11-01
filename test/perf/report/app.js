"use strict";
// Loads every perf run record from okami.mom's PDS at view time, so an old
// run's page compares against runs made after it.
(() => {
  const own = JSON.parse(document.getElementById("run").textContent);
  const status = document.getElementById("records-status");
  const picker = document.getElementById("compare");
  const dark = matchMedia("(prefers-color-scheme: dark)");
  const theme = () => (dark.matches ? "dark" : "default");
  const charts = [];
  dark.addEventListener("change", () =>
    charts.forEach((chart) => chart.setTheme(theme())),
  );
  addEventListener("resize", () => charts.forEach((chart) => chart.resize()));

  const exact = (value) =>
    value == null
      ? "—"
      : value.toLocaleString(undefined, { maximumFractionDigits: 2 });
  const bytes = (value) =>
    Math.abs(value) >= 1048576
      ? `${(value / 1048576).toFixed(1)} MiB`
      : `${exact(value)} B`;
  const isMain = (run) =>
    run.event === "push" && ["main", "refs/heads/main"].includes(run.ref);
  const label = (run) =>
    `${run.commit.slice(0, 8)} · ${run.event} · ${run.ref} · ${run.createdAt.slice(0, 10)}`;

  async function endpoint() {
    const response = await fetch(`https://plc.directory/${own.did}`);
    if (!response.ok) throw new Error(`plc.directory HTTP ${response.status}`);
    const document = await response.json();
    return document.service.find((service) => service.id === "#atproto_pds")
      .serviceEndpoint;
  }

  async function records(base) {
    const runs = [];
    let cursor;
    do {
      const url = new URL("/xrpc/com.atproto.repo.listRecords", base);
      url.search = new URLSearchParams({
        repo: own.did,
        collection: own.collection,
        limit: "100",
        ...(cursor ? { cursor } : {}),
      });
      const response = await fetch(url);
      if (!response.ok) throw new Error(`listRecords HTTP ${response.status}`);
      const page = await response.json();
      for (const item of page.records) {
        runs.push({
          ...item.value,
          rkey: item.uri.split("/").pop(),
          summary: JSON.parse(item.value.summary),
        });
      }
      cursor = page.records.length ? page.cursor : undefined;
    } while (cursor);
    return runs;
  }

  function cell(row, text, name) {
    const td = row.insertCell();
    td.textContent = text;
    td.dataset.label = name;
  }

  function compare(other) {
    const headers = [
      "metric (bytes)",
      "this run",
      "other run",
      "change",
      "change %",
    ];
    const table = document.createElement("table");
    const head = table.createTHead().insertRow();
    for (const name of headers)
      head.appendChild(document.createElement("th")).textContent = name;
    const body = table.createTBody();
    const rows = [];
    for (const [name, metric] of Object.entries(own.summary.gated)) {
      rows.push([name, metric.value, other.summary.gated[name]?.value]);
    }
    for (const [scenario, data] of Object.entries(own.summary.scenarios)) {
      const theirs = other.summary.scenarios[scenario] ?? {
        memory: {},
        wire: {},
      };
      for (const kind of ["memory", "wire"]) {
        for (const [name, value] of Object.entries(data[kind])) {
          rows.push([`${scenario} ${kind} ${name}`, value, theirs[kind][name]]);
        }
      }
    }
    for (const [name, mine, theirs] of rows) {
      const row = body.insertRow();
      const delta = theirs == null ? null : mine - theirs;
      cell(row, name, headers[0]);
      cell(row, exact(mine), headers[1]);
      cell(row, exact(theirs), headers[2]);
      cell(
        row,
        delta == null ? "—" : (delta > 0 ? "+" : "") + exact(delta),
        headers[3],
      );
      cell(
        row,
        delta == null || !theirs
          ? "—"
          : `${((100 * delta) / theirs).toFixed(2)}%`,
        headers[4],
      );
      if (delta > 0) row.classList.add("worse");
    }
    document.getElementById("compare-table").replaceChildren(table);
  }

  function trends(main) {
    const container = document.getElementById("trends");
    const commits = main.map((run) => run.commit.slice(0, 8));
    const here = main.findIndex((run) => run.rkey === own.rkey);
    for (const [name, metric] of Object.entries(own.summary.gated)) {
      const section = container.appendChild(document.createElement("section"));
      section.appendChild(document.createElement("h3")).textContent = name;
      const box = section.appendChild(document.createElement("div"));
      box.className = "chart";
      box.setAttribute("role", "img");
      box.setAttribute("aria-label", `${name} across main pushes`);
      const values = main.map((run) => run.summary.gated[name]?.value ?? null);
      const chart = echarts.init(box, theme(), { renderer: "canvas" });
      chart.setOption({
        backgroundColor: "transparent",
        animation: false,
        grid: { left: 8, right: 16, top: 24, bottom: 56, containLabel: true },
        tooltip: {
          trigger: "axis",
          valueFormatter: (value) => `${exact(value)} bytes`,
        },
        xAxis: { type: "category", data: commits },
        yAxis: {
          type: "value",
          scale: true,
          // Keep the budget line in view even when every value is far below it.
          max: ({ max }) =>
            metric.budget == null ? max : Math.max(max, metric.budget),
          axisLabel: { formatter: bytes },
        },
        dataZoom: [
          { type: "inside" },
          { type: "slider", height: 18, bottom: 8 },
        ],
        series: [
          {
            name,
            type: "line",
            data: values,
            symbolSize: 5,
            connectNulls: false,
            markLine:
              metric.budget == null
                ? undefined
                : {
                    symbol: "none",
                    silent: true,
                    lineStyle: { type: "dashed", color: "#c0526f" },
                    label: {
                      position: "insideEndTop",
                      formatter: `budget ${bytes(metric.budget)}`,
                    },
                    data: [{ yAxis: metric.budget }],
                  },
            markPoint:
              here < 0
                ? undefined
                : {
                    data: [{ coord: [here, values[here]], value: "this run" }],
                    symbolSize: 36,
                  },
          },
        ],
      });
      charts.push(chart);
    }
  }

  async function main() {
    const runs = await records(await endpoint().catch(() => own.pds));
    runs.sort((a, b) => b.createdAt.localeCompare(a.createdAt));
    const others = runs.filter((run) => run.rkey !== own.rkey);
    const mainRuns = runs
      .filter(isMain)
      .sort(
        (a, b) =>
          a.committedAt.localeCompare(b.committedAt) ||
          a.createdAt.localeCompare(b.createdAt),
      );
    status.textContent = `${runs.length} runs recorded, ${mainRuns.length} on main.`;
    if (mainRuns.length) trends(mainRuns);
    else
      document.getElementById("trends").textContent =
        "No main push has been recorded yet.";
    if (!others.length) {
      picker.closest("label").hidden = true;
      document.getElementById("compare-table").textContent =
        "No other run has been recorded yet.";
      return;
    }
    for (const run of others) picker.add(new Option(label(run), run.rkey));
    const baseline = others.find(
      (run) => isMain(run) && run.commit === own.baseCommit,
    );
    picker.value = (baseline ?? others[0]).rkey;
    picker.disabled = false;
    const select = () =>
      compare(others.find((run) => run.rkey === picker.value));
    picker.addEventListener("change", select);
    select();
  }

  main().catch((error) => {
    status.textContent = `Could not load runs from the records: ${error.message}`;
  });
})();
