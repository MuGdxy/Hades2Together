"use strict";

// Test-only two-instance probe (tools/dual, docs/dual-instance.md).
const dualPanel = document.getElementById("dualPanel");
const dualStatus = document.getElementById("dualStatus");

function renderDual(result) {
  if (result.error) return result.error;
  if (result.latency && result.relay) return `延迟已设为 ${result.latency}（生效=${result.applied}）`;
  if (!result.instances) return JSON.stringify(result, null, 2);
  const lines = [`${result.map} · TCP ${result.endpoint} · lockClosed=${result.lockClosed}`];
  for (const row of result.instances) {
    lines.push(`${row.name}: pid=${row.pid ?? "—"} windows=${(row.windows ?? []).join(" | ") || "—"} ` +
      `room=${row.room ?? "—"} frames=${row.frames ?? "—"} advancing=${row.advancing}`);
  }
  lines.push(`guest seat=${result.guestSeat ?? "—"} connection=${result.guestConnection ?? "—"} lastRoundTripMs=${result.lastRoundTripMs ?? "—"}`);
  // Room-entry barrier (D036), read-only.
  const sync = result.authority?.roomSync;
  if (sync) {
    lines.push(`进房同步 ${sync.phase} inst=${sync.inst} room=${sync.room} 就绪=${sync.ready} 等待=${sync.wait} ` +
      `开始=${sync.startedAt} 放行=${sync.releasedAt} 超时=${sync.timedOut} 缺席=${sync.missing} 原因=${sync.reason}`);
  }
  // Latency relay between guest and authority (tools/dual/latency.py).
  const relay = result.latency?.relay ?? result.relay;
  if (relay && relay.rttMs !== undefined) {
    lines.push(`延迟中转 往返=${relay.rttMs}ms 抖动=${relay.jitterMs}ms 连接=${relay.open}/${relay.connections} ` +
      `上行实测均值=${relay.upRealMeanMs}ms 下行实测均值=${relay.downRealMeanMs}ms`);
  }
  const ready = result.guestRoomReady;
  if (ready && ready.inst) lines.push(`访客 roomReady inst=${ready.inst} due=${ready.dueAt} sent=${ready.sentAt} mode=${ready.mode}`);
  return lines.join("\n");
}

dualPanel?.addEventListener("click", async (event) => {
  const op = event.target.closest("button[data-op]")?.dataset.op;
  if (!op) return;
  const buttons = [...dualPanel.querySelectorAll("button")];
  buttons.forEach((button) => { button.disabled = true; });
  dualStatus.hidden = false;
  dualStatus.textContent = op === "status" ? "正在读取双实例状态…" : `正在执行 ${op}…`;
  try {
    const query = op === "latency"
      ? { op, rtt: document.getElementById("dualRtt").value || "0", jitter: document.getElementById("dualJitter").value || "0" }
      : { op };
    const response = op === "status"
      ? await fetch("/api/dual")
      : await fetch(`/api/dual/action?${new URLSearchParams(query)}`, { method: "POST" });
    dualStatus.textContent = renderDual(await response.json());
  } catch (error) {
    dualStatus.textContent = String(error);
  } finally {
    buttons.forEach((button) => { button.disabled = false; });
  }
});
