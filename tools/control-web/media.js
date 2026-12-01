"use strict";

// Test-only OBS recording (tools/media, docs/media.md). Same backend as
// `h2t.ps1 record start|stop|status`.
const recordPanel = document.getElementById("recordPanel");
const recordStatus = document.getElementById("recordStatus");

function renderRecord(result) {
  if (result.error) return result.error;
  const lines = [];
  if (result.state === "recording") {
    lines.push(`录制中 ${result.label} (${result.layout}) → ${result.outDir}`);
    for (const item of result.items ?? []) lines.push(`  ${item.role}: pid=${item.pid} 源 ${item.source.join("×")}`);
  } else if (result.state === "stopped") {
    lines.push(`已停止 ${result.label ?? ""}`);
    if (result.file) lines.push(`文件 ${result.file}`, `时长 ${result.duration ?? "—"} s（墙钟 ${result.wallSeconds} s） 大小 ${result.bytes} B 非黑屏=${result.notBlack}`);
    if (result.obs) lines.push(`OBS: ${result.obs}`);
  } else if ("obsRunning" in result) {
    lines.push(`OBS ${result.obsRunning ? "运行中" : "未运行"} · 录制=${result.recording}` +
      (result.recording ? ` ${result.label} ${result.timecode} ${result.bytes} B` : ""));
    if (result.last?.file) lines.push(`上一段 ${result.last.file} ${result.last.duration ?? "—"} s`);
  }
  return lines.length ? lines.join("\n") : JSON.stringify(result, null, 2);
}

recordPanel?.addEventListener("click", async (event) => {
  const op = event.target.closest("button[data-op]")?.dataset.op;
  if (!op) return;
  const buttons = [...recordPanel.querySelectorAll("button")];
  buttons.forEach((button) => { button.disabled = true; });
  recordStatus.hidden = false;
  recordStatus.textContent = `正在执行 ${op}…`;
  try {
    let response;
    if (op === "status") {
      response = await fetch("/api/record");
    } else if (op === "start") {
      const label = document.getElementById("recordLabel").value.trim() || "demo";
      const layout = document.getElementById("recordLayout").value;
      response = await fetch(`/api/record/action?${new URLSearchParams({ op, label, layout })}`, { method: "POST" });
    } else {
      response = await fetch(`/api/record/action?${new URLSearchParams({ op })}`, { method: "POST" });
    }
    recordStatus.textContent = renderRecord(await response.json());
  } catch (error) {
    recordStatus.textContent = String(error);
  } finally {
    buttons.forEach((button) => { button.disabled = false; });
  }
});
