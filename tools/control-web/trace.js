"use strict";

// Test-only snapshot v2 trace recorder (tools/trace, docs/view-protocol.md).
const tracePanel = document.getElementById("tracePanel");
const traceStatus = document.getElementById("traceStatus");

function renderTraces(result) {
  if (result.error) return result.error;
  if (result.started) return `录制中：${result.started}（${result.seconds} 秒，席位 ${result.seat}，pid ${result.pid}）。完成后点“列出轨迹”。`;
  if (result.info) return [result.name, ...result.info].join("\n");
  const rows = result.traces ?? [];
  if (!rows.length) return `${result.directory}\n（没有轨迹）`;
  return [result.directory, ...rows.map((row) => `${row.name} ${row.bytes} B ${row.modified}\n  ${row.result}`)].join("\n");
}

tracePanel?.addEventListener("click", async (event) => {
  const button = event.target.closest("button[data-op]");
  const name = event.target.closest("[data-trace]")?.dataset.trace;
  if (!button && !name) return;
  traceStatus.hidden = false;
  try {
    let response;
    if (button?.dataset.op === "record") {
      const params = new URLSearchParams({
        op: "record",
        seconds: document.getElementById("traceSeconds").value,
        seat: document.getElementById("traceSeat").value,
      });
      response = await fetch(`/api/trace/action?${params}`, { method: "POST" });
    } else {
      response = await fetch("/api/trace");
    }
    const result = await response.json();
    traceStatus.textContent = renderTraces(result);
    if (result.traces?.length) {
      // Show the newest trace's info under the list.
      const info = await (await fetch(`/api/trace?${new URLSearchParams({ name: result.traces[0].name })}`)).json();
      if (info.info) traceStatus.textContent += "\n\n" + renderTraces(info);
    }
  } catch (error) {
    traceStatus.textContent = String(error);
  }
});
