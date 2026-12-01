"use strict";

// Test-only guest view (tools/trace, docs/guest-view.md): replay a trace into
// the guest, read its view status, capture its window. Same backend as
// `h2t.ps1 view replay|status|capture`.
const viewPanel = document.getElementById("viewPanel");
const viewStatus = document.getElementById("viewStatus");

function renderView(result) {
  if (result.error) return result.error;
  const view = result.view ?? {};
  const lines = [];
  if (result.replay) lines.push(`replay: ${result.replay.state} sent=${result.replay.sent}/${result.replay.records}`);
  if (result.capture) lines.push(...result.capture);
  if (view.gate) lines.push(`gate installed=${view.gate.installed} startRoom=${view.gate.startRoom} installedBeforeStartRoom=${view.gate.installedBeforeStartRoom}`);
  if (view.gateRejected) lines.push("rejected " + Object.entries(view.gateRejected).map(([k, v]) => `${k}=${v}`).join(" "));
  if (view.gateStock) lines.push("stock " + Object.entries(view.gateStock).map(([k, v]) => `${k}=${v}`).join(" "));
  if (view.view) lines.push(`view delay=${view.view.delay} renderTick=${view.view.renderTick} received=${view.view.received}`);
  if (view.seatDeviation) lines.push(`seat deviation last=${view.seatDeviation.last} max=${view.seatDeviation.max}`);
  // Own seat prediction (src/client/own_seat.lua), read-only.
  const own = view.ownSeat;
  if (own) {
    lines.push(`本席 本地=${own.local} 权威=${own.authority} ack=${own.ack} 当前误差=${own.errNow} ` +
      `误差中位/p95/最大=${own.errMedian}/${own.errP95}/${own.errMax} 平滑=${own.smooth} 瞬移=${own.snap} 暂停=${own.pause} 稳态=${own.steady}`);
    lines.push(`本席 HUD 本地 hp=${own.hudLocalHp}/${own.hudLocalMhp} mp=${own.hudLocalMp}/${own.hudLocalMmp} · ` +
      `权威 hp=${own.hudAuthHp}/${own.hudAuthMhp} mp=${own.hudAuthMp}/${own.hudAuthMmp}`);
  }
  const input = view.ownInput;
  if (input) lines.push(`本席输入 脚本=${input.run} 进行中=${input.active} 手柄=${input.pad} 本地延迟=${input.localLatencyMs} 权威延迟=${input.authLatencyMs}`);
  for (const p of view.puppets ?? []) lines.push(`puppet ${p.k} ${p.c} ${p.n} id=${p.id} x=${p.x} y=${p.y} clip=${p.clip}`);
  return lines.length ? lines.join("\n") : JSON.stringify(result, null, 2);
}

viewPanel?.addEventListener("click", async (event) => {
  const op = event.target.closest("button[data-op]")?.dataset.op;
  if (!op) return;
  const buttons = [...viewPanel.querySelectorAll("button")];
  buttons.forEach((button) => { button.disabled = true; });
  viewStatus.hidden = false;
  viewStatus.textContent = `正在执行 ${op}…`;
  try {
    let response;
    if (op === "status") {
      response = await fetch("/api/view");
    } else if (op === "replay") {
      const trace = document.getElementById("viewTrace").value.trim();
      response = await fetch(`/api/view/action?${new URLSearchParams({ op, trace })}`, { method: "POST" });
    } else {
      const label = document.getElementById("viewLabel").value.trim() || "shot";
      response = await fetch(`/api/view/action?${new URLSearchParams({ op, label })}`, { method: "POST" });
    }
    viewStatus.textContent = renderView(await response.json());
  } catch (error) {
    viewStatus.textContent = String(error);
  } finally {
    buttons.forEach((button) => { button.disabled = false; });
  }
});
