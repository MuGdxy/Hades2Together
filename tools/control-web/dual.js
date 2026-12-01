"use strict";

// Test-only two-instance probe (tools/dual, docs/dual-instance.md).
const dualPanel = document.getElementById("dualPanel");
const dualStatus = document.getElementById("dualStatus");

function renderDual(result) {
  if (result.error) return result.error;
  if (!result.instances) return JSON.stringify(result, null, 2);
  const lines = [`${result.map} · TCP ${result.endpoint} · lockClosed=${result.lockClosed}`];
  for (const row of result.instances) {
    lines.push(`${row.name}: pid=${row.pid ?? "—"} windows=${(row.windows ?? []).join(" | ") || "—"} ` +
      `room=${row.room ?? "—"} frames=${row.frames ?? "—"} advancing=${row.advancing}`);
  }
  lines.push(`guest seat=${result.guestSeat ?? "—"} connection=${result.guestConnection ?? "—"} lastRoundTripMs=${result.lastRoundTripMs ?? "—"}`);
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
    const response = op === "status"
      ? await fetch("/api/dual")
      : await fetch(`/api/dual/action?${new URLSearchParams({ op })}`, { method: "POST" });
    dualStatus.textContent = renderDual(await response.json());
  } catch (error) {
    dualStatus.textContent = String(error);
  } finally {
    buttons.forEach((button) => { button.disabled = false; });
  }
});
