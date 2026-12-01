"use strict";

// Test-only resident trio server panel (tools/trio, docs/trio.md, D052).
// GET /api/trio is read-only; buttons POST /api/trio/action, the CLI backend
// under the trio lock (409 when a task holds it).
const trioPanel = document.getElementById("trioPanel");
const trioView = document.getElementById("trioView");
const trioAction = document.getElementById("trioAction");
let trioBusy = false;

const dash = (v) => (v === undefined || v === null || v === "" ? "—" : v);

function renderTrio(r) {
  if (r.error) return `读取失败：${r.error}`;
  const lines = [];
  const lock = r.lock ?? {};
  lines.push(lock.held
    ? `锁：${lock.owner}（${lock.branch} ${lock.commit}）已持有 ${lock.heldSeconds}s，自 ${lock.startedAt}`
    : `锁：空闲${lock.stale ? "（陈旧锁待回收）" : ""}；上次 ${dash(lock.lastHolder?.owner)} ${dash(lock.lastHolder?.branch)} 释放于 ${dash(lock.lastHolder?.releasedAt)}`);
  lines.push(`build：${dash(r.build?.branch)} ${dash(r.build?.commit)} 同步于 ${dash(r.build?.syncedAt)} 由 ${dash(r.build?.by)}`);
  for (const i of r.instances ?? []) {
    lines.push(`${i.name}: pid=${dash(i.pid)} 在线=${i.running} 角色=${dash(i.role)} 席=${dash(i.seat)}${i.expectedSeat ? "/" + i.expectedSeat : ""} ` +
      `房间=${dash(i.room)} 心跳=${dash(i.heartbeatAgeSeconds)}s build=${dash(i.build)} 穿透=${dash(i.mouse)}`);
  }
  lines.push(`名单：${dash(r.roster)} 席位正确=${r.seatsOk}`);
  for (const [name, s] of Object.entries(r.seats ?? {})) {
    lines.push(`${name}（席 ${dash(s.seat)}）连接=${dash(s.connection)} 房间=${dash(s.localRoom)} 输入→权威=${dash(s.authLatencyMs)}ms ` +
      `输入→本地=${dash(s.localLatencyMs)}ms 回执=${dash(s.ackLatencyMs)}ms 误差中位=${dash(s.errMedian)} 朝向中位=${dash(s.angleMedian)}° ` +
      `中转 往返=${dash(s.relay?.rttMs)}ms 抖动=${dash(s.relay?.jitterMs)}ms`);
  }
  lines.push(`房间：${dash(r.room)} id=${dash(r.roomId)} 敌人=${dash(r.enemies)} 跨图投票=${dash(r.exitVote)} god=${dash(r.god)}`);
  const sync = r.roomSync;
  if (sync) lines.push(`进房屏障：${sync.phase} inst=${dash(sync.inst)} 就绪=${dash(sync.ready)} 等待=${dash(sync.wait)} 放行=${dash(sync.releasedAt)} 超时=${dash(sync.timedOut)}`);
  lines.push(`席位上下文：${typeof r.seatContext === "string" ? r.seatContext : JSON.stringify(r.seatContext)}；伤害作用域 installed=${dash(r.seatScope?.installed)}`);
  for (const [name, iso] of Object.entries(r.isolation ?? {})) {
    if (!iso) { lines.push(`${name} 隔离：未提供`); continue; }
    const d = iso.sinceReset ?? iso.counters ?? {};
    lines.push(`${name} 隔离：rejected=${dash(d.gateRejected)} persist=${dash(d.gatePersist)} platform=${dash(d.gatePlatform)} ` +
      `foreign=${dash(iso.viewLocalForeign)} sendRefused=${dash(iso.viewSendRefused)}`);
  }
  for (const [key, c] of Object.entries(r.config ?? {})) {
    lines.push(`配置 ${key}：生效=${dash(c.effective)}s 包内=${dash(c.packageFile)} 覆盖=${dash(c.override)}`);
  }
  lines.push(`网页：${dash(r.web?.url)} 在线=${r.web?.online}`);
  return lines.join("\n");
}

async function refreshTrio() {
  if (trioBusy || !trioPanel?.open) return;
  try {
    const response = await fetch("/api/trio");
    trioView.textContent = renderTrio(await response.json());
  } catch (error) {
    trioView.textContent = String(error);
  }
}

trioPanel?.addEventListener("click", async (event) => {
  const op = event.target.closest("button[data-op]")?.dataset.op;
  if (!op) return;
  let query = { op };
  if (op === "enter") query = { op, map: document.getElementById("trioMap").value };
  if (op === "latency") query = { op, seat: document.getElementById("trioSeat").value,
    rtt: document.getElementById("trioRtt").value || "0", jitter: document.getElementById("trioJitter").value || "0" };
  if (op === "mouse-on" || op === "mouse-off") query = { op: "mouse", on: op === "mouse-on" ? "on" : "off" };
  if (op === "config") query = { op, key: document.getElementById("trioConfigKey").value, value: document.getElementById("trioConfigValue").value };
  const buttons = [...trioPanel.querySelectorAll("button")];
  buttons.forEach((b) => { b.disabled = true; });
  trioBusy = true;
  trioAction.hidden = false;
  trioAction.textContent = `正在执行 ${query.op}…`;
  try {
    const response = await fetch(`/api/trio/action?${new URLSearchParams(query)}`, { method: "POST" });
    const body = await response.json();
    trioAction.textContent = body.error ? `${response.status === 409 ? "锁被占用：" : "失败："}${body.error}` : JSON.stringify(body, null, 2);
  } catch (error) {
    trioAction.textContent = String(error);
  } finally {
    trioBusy = false;
    buttons.forEach((b) => { b.disabled = false; });
    refreshTrio();
  }
});

refreshTrio();
setInterval(refreshTrio, 3000);
