"use strict";

// Test-only duo bots (tools/bots, docs/bots.md): the same backend as h2t.ps1 bots.
const botsPanel = document.getElementById("botsPanel");
const botsStatus = document.getElementById("botsStatus");

function renderBots(result) {
  if (result.error) return result.error;
  if (result.started) return `已开始：pid ${result.pid}，席位 ${result.seats.join(",")}，${result.seconds} 秒。`;
  const state = result.state;
  if (!state) return result.running ? `运行中（pid ${result.pid}），还没有状态。` : "没有运行记录。";
  const lines = [
    `${result.running === false ? "已结束" : state.state} run=${state.run} 用时 ${state.elapsed}/${state.seconds} s` +
      (state.reason ? ` 原因 ${state.reason}` : ""),
    `房间 ${state.room?.name ?? "-"} combat=${state.room?.combat} 敌人 ${state.enemies}`,
  ];
  for (const [seat, s] of Object.entries(state.seats ?? {})) {
    lines.push(`席 ${seat}: 目标 ${s.targetName ?? "-"} (${s.target ?? "-"}) 距离 ${s.distance ?? "-"} ${s.mode}` +
      ` 出招 ${s.presses} 最近 ${s.lastPressAt ?? "-"} 命中 ${s.hits} 伤害 ${s.damage} 击杀 ${s.kills}`);
  }
  lines.push(`不同目标同时攻击占比 ${state.distinctAttackingFraction ?? "-"}（${state.time?.attackingDistinct ?? 0}/${state.time?.attackingBoth ?? 0} s）`);
  if (state.guest && Object.keys(state.guest).length) {
    lines.push(`访客本地开火 ${state.guest.firedLocal} padSeq ${state.guest.padSeq} padApplied ${state.guest.padApplied}`);
  }
  return lines.join("\n");
}

botsPanel?.addEventListener("click", async (event) => {
  const button = event.target.closest("button[data-op]");
  if (!button) return;
  botsStatus.hidden = false;
  try {
    let response;
    if (button.dataset.op === "start") {
      const params = new URLSearchParams({
        op: "start",
        seats: document.getElementById("botsSeats").value,
        seconds: document.getElementById("botsSeconds").value,
      });
      response = await fetch(`/api/bots/action?${params}`, { method: "POST" });
    } else if (button.dataset.op === "stop") {
      response = await fetch("/api/bots/action?op=stop", { method: "POST" });
    } else {
      response = await fetch("/api/bots");
    }
    botsStatus.textContent = renderBots(await response.json());
  } catch (error) {
    botsStatus.textContent = String(error);
  }
});
