"use strict";

const $ = (id) => document.getElementById(id);
const node = (tag, text) => Object.assign(document.createElement(tag), { textContent: text });
const modes = { polling: "权威本机控制", observer: "只读观察", play: "远端玩家 · 只读" };
const connectionNames = { connecting: "连接中", joined: "已入席", retrying: "等待重连" };
let lastStatus, selectedRun, selectedFile, historyRevision = 0, recordRevision = 0;
let readOnly = true, refreshing = false;

function fields(line) {
  return Object.fromEntries([...line.matchAll(/(?:^| )(\w+)=([^ ]*)/g)].map(([, key, value]) => [key, value]));
}

function heldBoonsText(hero) {
  if (hero?.heldBoons === undefined) return "状态未提供";
  if (hero.heldBoons === "none") return "无";
  return hero.heldBoons.split(",").map((value) => {
    const [name, rarity, stacks] = value.split(":");
    return name + "（" + rarity + "，" + stacks + " 层）";
  }).join("、");
}

// D080 presence: state, the reason of its last change, the gap since the last upstream frame.
const presenceStates = { online: "在线", suspect: "疑似掉线", offline: "离线 · 保留席位" };
const presenceReasons = { joined: "入席", heartbeat: "心跳恢复", "heartbeat-timeout": "心跳超时", closed: "连接关闭",
  "offline-msg": "离线指令" };
function presenceText(p) {
  return [presenceStates[p.state] || p.state, presenceReasons[p.reason] || p.reason,
    p.gap !== "none" ? "距上次到达 " + Number(p.gap).toFixed(1) + " 秒" : undefined,
    "最大间隔 " + Number(p.maxGap).toFixed(2) + " 秒", "转换 " + p.transitions + " 次"].filter(Boolean).join(" · ");
}

function aliveText(alive, hp) {
  if (alive === "true") return "是";
  if (alive === "false") return hp?.startsWith("0/") ? "本房倒地" : "否";
}

function readStatus(status) {
  const lines = status.split(/\r?\n/);
  const field = (name) => lines.find((line) => line.startsWith(name + "="))?.slice(name.length + 1);
  const mode = field("control");
  const body = lines.find((line) => line.startsWith("bodies ")) || "";
  const rosterLine = lines.find((line) => line.startsWith("OK role=")) || "";
  const roster = rosterLine.split(" roster=")[1] || "";
  const players = [...roster.matchAll(/(?:^| )(\d+):([^\r\n]+?):(up|down)(?= |$)/g)]
    .map(([, seat, name, connection]) => ({ seat, name, connection }));
  const map = body.match(/(?:^| )map=(\S+)/)?.[1];
  const committedRoom = fields(lines.find((line) => line.startsWith("room=")) || "");
  const night = fields(lines.find((line) => line.startsWith("night=")) || "");
  // One field per roster seat, the same for every seat (D049, dev/status.lua Game:BodyReport):
  // <seat>:<name>:<input> [id=<unit>:x=..:y=..] [appliedSeq=..] ...
  const rows = players.map((player) => {
    const prefix = " " + player.seat + ":" + player.name + ":";
    const start = body.indexOf(prefix);
    return { player, start, end: start + prefix.length };
  }).filter((row) => row.start >= 0).sort((a, b) => a.start - b.start);
  const seatRows = new Map(rows.map(({ player, end }, index) =>
    [player, body.slice(end, rows[index + 1]?.start)]));
  const claims = lines.filter((line) => line.startsWith("claim reward=")).map(fields);
  const heroes = lines.filter((line) => line.startsWith("hero id=")).map(fields);
  const unbound = new Set(lines.filter((line) => line.startsWith("unbound seat=")).map((line) => fields(line).seat));
  // D080: the one online state per seat (authority/server.lua presence lines).
  const presence = new Map(lines.filter((line) => line.startsWith("presence seat=")).map(fields)
    .map((entry) => [entry.seat, entry]));
  for (const player of players) {
    player.presence = presence.get(player.seat);
    const row = seatRows.get(player);
    const actor = row?.match(/(?:^| )id=(\d+)(?::x=(-?\d+):y=(-?\d+))?/);
    const info = row ?? "";
    const id = unbound.has(player.seat) ? undefined : actor;
    const hero = heroes.find((entry) => entry.seat === player.seat || (!entry.seat && entry.id === id?.[1]));
    player.actor = hero?.id ?? id?.[1];
    player.hp = hero?.hp;
    player.alive = hero?.alive;
    player.position = hero?.x !== undefined ? hero.x + ", " + hero.y :
      (id?.[2] === undefined ? undefined : id[2] + ", " + id[3]);
    player.held = unbound.has(player.seat) ? "尚无绑定角色" : heldBoonsText(hero);
    player.applied = info.match(/\bappliedSeq=(\d+)/)?.[1];
    player.offline = info.match(/\bofflineBatch=(\d+)/)?.[1];
    player.load = info.match(/\bload=(\d+)/)?.[1];
    player.publication = info.match(/\bpublication=(\d+)/)?.[1];
    player.staff = row?.match(/(?:^| )staff=(.+)$/)?.[1];
    player.state = row?.split(" id=")[0];
  }
  return { mode, authority: /^OK role=serve players=/.test(rosterLine),
    room: committedRoom.room || (night.night ? undefined : map), roomId: committedRoom.id,
    night, tick: field("tick"), players, claims,
    connection: field("connection"), seat: field("seat"), sent: field("sentSeq"), reason: field("reason"),
    heroes, enemies: lines.filter((line) => line.startsWith("enemy id=")),
    receipts: lines.filter((line) => /^(OK |ERR |claim reward=.* state=consumed )/.test(line) &&
      !/^OK (role=|none$|\d+:)/.test(line)).map((line) => line.replace(
      /^claim reward=(\d+) kind=(\S+) seat=(\d+) state=consumed choice=(.+)$/,
      "席 $3 已领取 $4（$2，奖励 $1）")).concat(
      lines.filter((line) => line.startsWith("enter="))),
    queued: lines.some((line) => line.startsWith("queue=")) };
}

function button(label, handler) {
  const el = node("button", label);
  el.type = "button";
  el.addEventListener("click", handler);
  return el;
}

function renderPlayers(status) {
  const cards = status.players.map((player) => {
    const card = node("article", "");
    card.className = "player";
    const p = player.presence;
    const connection = node("span", p ? presenceText(p) : (player.connection === "up" ? "在线" : "离线 · 保留席位"));
    connection.className = p ? (p.state === "offline" ? "down" : p.state === "suspect" ? "suspect" : "up") : player.connection;
    card.append(node("h3", "席 " + player.seat + " · " + player.name), connection);
    const details = node("dl", "");
    for (const [label, value] of [
      ["角色 ID", player.actor], ["生命", player.hp], ["存活", aliveText(player.alive, player.hp)],
      ["位置 X, Y", player.position], ["最近应用序号", player.applied],
      ["离线中立批次", player.offline], ["房间装载", player.load], ["发布代际", player.publication],
      ["原版输入", player.state], ["最近法杖装备结果", player.staff === "equipped" ? "已装备" : player.staff],
      ["持有的波塞冬祝福", player.held]
    ]) {
      if (value !== undefined) details.append(node("dt", label), node("dd", value));
    }
    card.append(details);
    if (!readOnly) {
      if (player.connection === "up") {
        card.append(button("选作输入席", () => { $("seat").value = player.seat; $("axisX").focus(); }),
          button("断线", () => send("player/remove", { who: player.seat })));
      } else {
        card.append(button("按原名重连", () => send("player/add", { name: player.name })));
      }
    }
    return card;
  });
  for (const hero of status.heroes) {
    if (status.players.some((player) => player.actor === hero.id)) continue;
    const card = node("article", "");
    card.className = "player";
    card.append(node("h3", (hero.seat ? "席 " + hero.seat + " · " : "") + "角色 " + hero.id));
    if (hero.connected !== undefined) card.append(node("span", hero.connected === "true" ? "在线" : "离线 · 保留席位"));
    card.append(node("p", "生命 " + hero.hp + (hero.kind ? " · " + hero.kind : "") +
      (hero.x === undefined ? "" : " · 位置 " + hero.x + ", " + hero.y)),
      node("p", "持有的波塞冬祝福：" + heldBoonsText(hero)));
    cards.push(card);
  }
  if (!status.players.length) for (const enemy of status.enemies) cards.push(node("p", enemy));
  $("players").replaceChildren(...(cards.length ? cards : [node("p", "当前状态未提供角色或名册。")]));
}

function renderBoons(claims) {
  const panel = $("boons");
  const key = JSON.stringify([readOnly, claims]);
  if (panel.dataset.view === key) return;
  panel.dataset.view = key;
  panel.hidden = claims.length === 0;
  $("boonClaims").replaceChildren(...claims.map((claim) => {
    const card = node("article", "");
    card.className = "player";
    card.append(node("h3", "席 " + claim.seat + " · 奖励 " + claim.reward));
    if (claim.state === "consumed") {
      card.append(node("p", "已领取 · " + claim.choice));
    } else {
      const options = (claim.options || "").split(",").filter(Boolean);
      card.append(node("p", "候选 · " + (options.join("、") || "暂无")));
      if (claim.selected) card.append(node("p", "待确认 · " + claim.selected));
      const grantOptions = claim.grantOptions ? claim.grantOptions.split(",") : [claim.grantOption].filter(Boolean);
      if (grantOptions.length) card.append(node("p", "可领取 · " + grantOptions.join("、")));
      if (!readOnly && claim.opportunity) {
        for (const option of grantOptions.filter((name) => options.includes(name))) {
          card.append(button("领取 " + option, () => send("boon", { seat: claim.seat, opportunity: claim.opportunity, option })));
        }
      }
    }
    return card;
  }));
}

function rememberStatus(text, updatedAt) {
  const details = node("details", "");
  details.append(node("summary", updatedAt ? new Date(updatedAt).toLocaleTimeString() : "本页读取"),
    node("pre", text));
  $("recent").prepend(details);
  if ($("recent").children.length > 8) $("recent").lastElementChild.remove();
}

async function refresh() {
  if (refreshing) return;
  refreshing = true;
  try {
    const response = await fetch("/api/live");
    if (!response.ok) throw new Error("HTTP " + response.status);
    const { status, updatedAt } = await response.json();
    const view = readStatus(status);
    const changed = lastStatus !== status || readOnly !== (view.mode !== "polling");
    readOnly = view.mode !== "polling";
    for (const id of ["join", "input", "gameCommands"]) $(id).hidden = readOnly;
    $("killAll").hidden = readOnly || !view.authority;
    $("mode").textContent = (modes[view.mode] || "等待游戏状态") + (view.queued ? " · 队列待处理" : "");
    $("room").textContent = [
      view.room === "unavailable" ? "等待房间确认" : view.room || "—",
      view.roomId && "房间 #" + view.roomId,
      view.night.roomGeneration && view.night.roomGeneration !== "none" && "载入世代 " + view.night.roomGeneration,
      view.night.night && "夜次 " + view.night.night,
      view.night.generation && view.night.generation !== "none" && "#" + view.night.generation,
      view.tick && "tick " + view.tick,
    ].filter(Boolean).join(" · ");
    $("updated").textContent = updatedAt ? new Date(updatedAt).toLocaleString() : "—";
    $("connection").hidden = view.mode !== "play";
    $("connection").textContent = [
      connectionNames[view.connection] || view.connection || "等待连接状态",
      view.seat && "本机席位 " + view.seat,
      view.sent && "本机已发送序号 " + view.sent,
      view.reason
    ].filter(Boolean).join(" · ");
    // Room-entry barrier (D036): the authority's roomSync line, read-only.
    const syncLine = status.split(/\r?\n/).find((line) => line.startsWith("roomSync "));
    $("roomSync").hidden = !syncLine;
    if (syncLine) {
      const sync = fields(syncLine.slice("roomSync ".length));
      $("roomSync").textContent = ["进房同步 " + (sync.phase === "waiting" ? "等待访客" : "运行中"),
        "inst " + sync.inst, sync.room, "就绪 " + sync.ready, "等待 " + sync.wait,
        "开始 " + sync.startedAt, "放行 " + sync.releasedAt,
        sync.timedOut === "true" ? "超时，缺席 " + sync.missing : "未超时"].join(" · ");
    }
    $("receipts").textContent = view.receipts.join("\n") || "—";
    $("raw").textContent = status;
    if (changed) renderPlayers(view);
    renderBoons(view.claims);
    if (status !== lastStatus) rememberStatus(status, updatedAt);
    lastStatus = status;
    $("liveError").hidden = true;
  } catch (error) {
    readOnly = true;
    lastStatus = undefined;
    for (const id of ["join", "input", "gameCommands"]) $(id).hidden = true;
    $("players").replaceChildren(node("p", "状态读取暂不可用。上次读数见下方记录。"));
    renderBoons([]);
    $("liveError").textContent = "读取失败 · " + error.message;
    $("liveError").hidden = false;
  } finally {
    refreshing = false;
  }
}

async function send(path, query) {
  if (readOnly) return;
  const list = $("commands");
  if (list.firstElementChild?.textContent === "本页尚未提交命令") list.firstElementChild.remove();
  const entry = node("li", "正在提交…");
  list.prepend(entry);
  if (list.children.length > 12) list.lastElementChild.remove();
  try {
    const params = new URLSearchParams(query).toString();
    const response = await fetch("/api/" + path + (params ? "?" + params : ""), { method: "POST" });
    const body = (await response.text()).trim();
    entry.textContent = new Date().toLocaleTimeString() + " · " +
      (response.ok ? body.replace(/^queued /, "已排队 · ") : "未排队 · " + body);
  } catch (error) {
    entry.textContent = "提交结果未知 · " + error.message;
  }
  refresh();
}

async function viewRecord(run, file) {
  const revision = ++recordRevision;
  selectedRun = run;
  selectedFile = file;
  $("recordName").textContent = run.id;
  $("recordFiles").replaceChildren(...run.files.map((name) => {
    const el = button(name, () => viewRecord(run, name));
    el.setAttribute("aria-pressed", String(name === file));
    return el;
  }));
  $("record").textContent = "正在读取 " + file + "…";
  try {
    const response = await fetch("/api/history/file?" + new URLSearchParams({ run: run.id, file }));
    if (!response.ok) throw new Error("HTTP " + response.status);
    const text = await response.text();
    if (revision === recordRevision) $("record").textContent = text || "文件为空。";
  } catch (error) {
    if (revision === recordRevision) $("record").textContent = "归档读取失败 · " + error.message;
  }
}

async function listHistory() {
  const revision = ++historyRevision;
  try {
    const response = await fetch("/api/history");
    if (!response.ok) throw new Error("HTTP " + response.status);
    const runs = await response.json();
    if (revision !== historyRevision) return;
    $("runs").replaceChildren(...(runs.length ? runs.map((run) =>
      button(run.id, () => viewRecord(run, run.files[0]))) : [node("p", "控制目录中暂无运行归档。")]));
    const current = runs.find((run) => run.id === selectedRun?.id);
    if (current) viewRecord(current, current.files.includes(selectedFile) ? selectedFile : current.files[0]);
    else if (selectedRun) {
      ++recordRevision;
      selectedRun = selectedFile = undefined;
      $("recordName").textContent = "选择一条运行记录";
      $("recordFiles").replaceChildren();
      $("record").textContent = "原选中的归档已不在列表中。";
    }
  } catch (error) {
    if (revision === historyRevision) $("runs").replaceChildren(node("p", "归档列表读取失败 · " + error.message));
  }
}

function changeView(view) {
  for (const [section, button] of [["live", "showLive"], ["history", "showHistory"]]) {
    $(section).hidden = section !== view;
    $(button).setAttribute("aria-pressed", String(section === view));
  }
  if (view === "history") listHistory();
  if (view === "live") refresh();
}

$("showLive").addEventListener("click", () => changeView("live"));
$("showHistory").addEventListener("click", () => changeView("history"));
$("reloadHistory").addEventListener("click", listHistory);
$("join").addEventListener("submit", (event) => {
  event.preventDefault();
  send("player/add", { name: $("name").value });
});
$("input").addEventListener("submit", (event) => {
  event.preventDefault();
  const actions = Array.from($("input").querySelectorAll("input:checked"), (el) => el.value);
  send("input", { seat: $("seat").value, x: $("axisX").value, y: $("axisY").value, actions: actions.join(" ") });
});
$("zero").addEventListener("click", () => {
  if ($("seat").reportValidity()) send("input", { seat: $("seat").value, x: "0", y: "0" });
});
$("gameCommands").addEventListener("submit", (event) => {
  event.preventDefault();
  send("enter", { map: $("map").value });
});
$("killAll").addEventListener("click", () => send("env/kill-all"));
refresh();
setInterval(() => { if (!$("live").hidden) refresh(); }, 1000);
