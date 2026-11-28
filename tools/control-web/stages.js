(() => {
  const el = (id) => document.getElementById(id);
  const variants = {
    Hub_Main: [["none", "四席就绪"]],
    QuestUnlockMoros: [["Ready", "条件已满足 · 未领取"], ["Unmet", "条件未满足"]],
    F_Combat01: [["Combat", "固定敌人"], ["BoonReady", "可准备祝福"], ["DoorReady", "可准备门"]],
  };
  const states = {
    queued: "准备排队中", staged: "已准备", starting: "已请求启动", unconfirmed: "启动中或等待读回",
    running: "运行中", ready: "已达到预设条件", stopped: "已停止", error: "准备失败",
  };
  const missing = "—";
  let view;
  let readOnly = false;
  let sending = false;
  let refreshing = false;
  let lastPlayers = "";
  let lastClaims = "";

  function node(tag, text) {
    const item = document.createElement(tag);
    if (text !== undefined) item.textContent = text;
    return item;
  }

  function truth(value) {
    return value === "true" ? "是" : value === "false" ? "否" : missing;
  }

  function facts(container, entries) {
    container.replaceChildren(...entries.flatMap(([name, value]) => [node("dt", name), node("dd", value || missing)]));
  }

  function options(select, entries) {
    const key = JSON.stringify(entries);
    if (select.dataset.options === key) return;
    const previous = select.value;
    select.replaceChildren(...entries.map(([value, text]) => new Option(text, value)));
    if (entries.some(([value]) => value === previous)) select.value = previous;
    select.dataset.options = key;
  }

  function formValues(form) {
    return Object.fromEntries(new FormData(form));
  }

  function notify(text, error = false) {
    const message = el("stageMessage");
    message.hidden = !text;
    message.textContent = text;
    message.dataset.error = String(error);
  }

  async function request(path, query, method = "GET") {
    const response = await fetch(path + "?" + new URLSearchParams(query), { method, cache: "no-store" });
    if (response.headers.get("Content-Type")?.includes("application/json")) {
      const data = await response.json();
      if (response.ok) return data;
      throw new Error(data.error);
    }
    throw new Error((await response.text()).trim() || response.statusText);
  }

  function playerButton(label, handler) {
    const button = node("button", label);
    button.type = "button";
    button.className = "quiet";
    button.addEventListener("click", handler);
    return button;
  }

  function drawPlayers(players, writable) {
    const key = JSON.stringify({ players, writable });
    if (key === lastPlayers) return;
    lastPlayers = key;
    el("stagePlayers").replaceChildren(...players.map((player) => {
      const card = node("article");
      card.className = "player";
      const title = node("h3", "请求席位 " + player.requestedSeat + " · " + player.requestedName);
      const detail = node("dl");
      facts(detail, [
        ["当前玩家", player.name], ["TCP 分配", player.assigned], ["管理状态", player.managed],
        ["连接", truth(player.connected)], ["保留席位", truth(player.reserved)],
        ["角色 ID", player.actor], ["输入绑定", truth(player.inputBound)], ["可输入", truth(player.eligible)],
      ]);
      card.append(title, detail);
      const seat = player.requestedSeat;
      const canDisconnect = ["connecting", "joined"].includes(player.managed);
      const canConnect = ["idle", "exited", "disconnected"].includes(player.managed)
        && player.connected !== "true" && (!player.name || player.name === player.requestedName);
      const reserved = player.reserved === "true";
      if (canDisconnect || canConnect) {
        const op = canDisconnect ? "disconnect" : reserved ? "rejoin" : "connect";
        const label = { disconnect: "断开", rejoin: "重连", connect: "连接" }[op];
        const button = playerButton(label, () => action(op, { seat }));
        button.disabled = !writable;
        card.append(button);
      }
      if (player.clientReceipt) {
        const receipt = node("pre", player.clientReceipt);
        receipt.className = "stage-player-receipt";
        card.append(receipt);
      }
      return card;
    }));
  }

  function drawClaims(claims, connected, writable) {
    const key = JSON.stringify({ claims, connected, writable });
    if (key === lastClaims) return;
    lastClaims = key;
    const list = el("stageClaims");
    list.hidden = !claims.length;
    list.replaceChildren(...claims.map((claim) => {
      const card = node("article");
      card.className = "player";
      card.append(node("h3", "席位 " + claim.seat + " · " + claim.kind));
      const detail = node("dl");
      facts(detail, [
        ["机会", claim.opportunity], ["状态", claim.state], ["候选", claim.options], ["选择", claim.choice || claim.selected],
      ]);
      card.append(detail);
      const choices = claim.grantOptions || claim.grantOption;
      if (writable && connected.includes(claim.seat) && choices && claim.opportunity && claim.state !== "consumed") {
        const buttons = node("div");
        buttons.className = "files";
        for (const option of choices.split(",")) {
          buttons.append(playerButton("领取 " + option, () => action("claim", {
            seat: claim.seat, opportunity: claim.opportunity, option,
          })));
        }
        card.append(buttons);
      }
      return card;
    }));
  }

  function render() {
    const selected = view?.id === el("stageSelect").value ? view : null;
    const summary = selected?.summary || {};
    const writable = !readOnly && !sending;
    const polling = Boolean(selected?.canAct);
    const state = selected?.state;
    const players = selected?.players || [];
    const doors = selected?.doors || [];
    const connected = players.filter((player) => player.managed === "joined" && player.connected === "true"
      && player.assigned === String(player.requestedSeat) && player.name === player.requestedName).map((player) => player.assigned);
    el("stagePrepare").querySelector("button").disabled = !writable;
    el("stageStart").disabled = !writable || state !== "staged";
    el("stageStop").disabled = !writable || !["starting", "unconfirmed", "running", "ready"].includes(state);
    el("stageConnectAll").disabled = !writable || !polling || players.every((player) => player.connected === "true");
    el("stagePlayersPanel").hidden = !players.length;
    options(el("stageInputSeat"), connected.map((seat) => [seat, "席位 " + seat]));
    for (const control of el("stageInput").elements) control.disabled = !writable || !connected.length;
    drawPlayers(players, writable && polling);
    el("stageWorld").hidden = !polling;
    el("stageKill").disabled = !writable || !polling;
    const nativeRoom = polling && summary.map === "F_Combat01" && summary.roomReady === "true" && summary.mapGeneration;
    for (const [formId, variant] of [["stageEnemy", "Combat"], ["stageBoon", "BoonReady"], ["stageDoor", "DoorReady"]]) {
      const form = el(formId);
      form.hidden = summary.combatState !== variant;
      form.querySelector("button").disabled = !writable || !nativeRoom
        || (variant === "DoorReady" && !doors.some((door) => door.eligible === "true"));
    }
    options(el("stageDoorId"), doors.filter((door) => door.eligible === "true")
      .map((door) => [door.stageDoor, door.stageDoor + " · " + (door.destination || missing)]));
    el("stageDoors").replaceChildren(...doors.map((door) => node("p", "门 " + door.stageDoor +
      " · 目的地 " + door.destination + " · 就绪 " + truth(door.readyToUse) + " · 使用中 " + truth(door.inUse))));
    drawClaims(selected?.claims || [], connected, writable && polling);
    facts(el("stageSummary"), [
      ["状态", states[state] || state], ["预设", selected?.preset], ["初始条件", selected?.variant],
      ["场景来源", summary.scene || (state === "staged" ? "原版权威包" : missing)],
      ["地图", summary.map], ["房间编号", summary.instance],
      ["载入世代", summary.mapGeneration], ["禁用存读档", truth(summary.saveDisabled)],
      ["房间就绪", truth(summary.roomReady)], ["四席就绪", truth(summary.partyReady)],
      ...(summary.combatState === "DoorReady" ? [["可准备场景门", truth(summary.doorReady)]] : []),
      ...(summary.combatState === "BoonReady" ? [["可准备场景祝福", truth(summary.boonReady)]] : []),
      ["待处理命令", selected?.queued ? "有" : selected ? "无" : missing],
    ]);
    const quest = selected?.quest?.find((row) => row.quest === "QuestUnlockMoros");
    el("stageQuest").hidden = !quest;
    if (quest) facts(el("stageQuestData"), [
      ["任务状态", quest.status], ["可交付", truth(summary.questReady)], ["原版预言清单", truth(quest.logPresent)],
      ["完成条件", truth(quest.completeEligible)], ["资源", quest.reward], ["奖励数量", quest.amount],
      ["权威资源余额", quest.wallet], ["累计获得", quest.lifetimeGained], ["本局获得", quest.runGained],
    ]);
    el("stageAuthority").hidden = !selected?.snapshot;
    el("stageReceipts").textContent = selected?.receipts?.join("\n") || missing;
    el("stageSnapshot").textContent = selected?.snapshot || "";
  }

  async function refresh() {
    if (refreshing || !el("stageSelect").value) return;
    const id = el("stageSelect").value;
    refreshing = true;
    try {
      const data = await request("/api/stage", { id });
      if (id === el("stageSelect").value) {
        view = data;
        readOnly = data.readOnly;
        if (data.error) notify(data.error, true);
        render();
      }
    } catch (error) {
      if (id === el("stageSelect").value) {
        view = null;
        notify(error.message, true);
        render();
      }
    } finally {
      refreshing = false;
      if (id !== el("stageSelect").value) refresh();
    }
  }

  async function list(preferred) {
    try {
      const data = await request("/api/stage", {});
      readOnly = data.readOnly;
      const select = el("stageSelect");
      options(select, [["", "选择场景"], ...data.stages.map((stage) => [
        stage.id, stage.id + " · " + stage.preset + (stage.variant === "none" ? "" : " / " + stage.variant),
      ])]);
      if (preferred) select.value = preferred;
      render();
      await refresh();
    } catch (error) {
      notify(error.message, true);
    }
  }

  async function action(op, values = {}) {
    const select = el("stageSelect");
    const previous = select.value;
    const id = op === "prepare" ? values.id : previous;
    if (sending || readOnly || !id) return;
    sending = true;
    render();
    try {
      const result = await request("/api/stage/action", { ...values, op, id }, "POST");
      if (previous === select.value) {
        notify(result.message);
        if (op === "prepare") await list(id);
        else await refresh();
      }
    } catch (error) {
      if (previous === select.value) notify(error.message, true);
    } finally {
      sending = false;
      render();
    }
  }

  function presetChanged() {
    const preset = el("stagePreset").value;
    options(el("stageVariant"), variants[preset]);
    el("stageVariantLabel").hidden = preset === "Hub_Main";
  }

  function submit(id, handler) {
    el(id).addEventListener("submit", (event) => {
      event.preventDefault();
      handler(formValues(event.currentTarget));
    });
  }

  el("stagePreset").addEventListener("change", presetChanged);
  el("stageSelect").addEventListener("change", () => { notify(""); render(); refresh(); });
  el("showStages").addEventListener("click", () => list());
  el("stageStart").addEventListener("click", () => action("start"));
  el("stageStop").addEventListener("click", () => action("stop"));
  el("stageConnectAll").addEventListener("click", () => action("connect", { seat: "all" }));
  el("stageKill").addEventListener("click", () => action("kill-all"));
  el("stageInputZero").addEventListener("click", () => action("input", {
    seat: el("stageInputSeat").value, x: "0", y: "0", actions: "",
  }));
  submit("stageSelectForm", () => list());
  submit("stagePrepare", (values) => action("prepare", values));
  submit("stageInput", (values) => action("input", values));
  for (const form of document.querySelectorAll("[data-stage-action]")) {
    submit(form.id, (values) => action(form.dataset.stageAction, { ...values, generation: view?.summary?.mapGeneration }));
  }
  presetChanged();
  setInterval(() => { if (!el("stages").hidden) refresh(); }, 1200);
})();
