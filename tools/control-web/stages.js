(() => {
  const el = (id) => document.getElementById(id);
  const variants = {
    Hub_Main: [["none", "四席就绪"]],
    QuestUnlockMoros: [["Ready", "条件已满足 · 未领取"], ["Unmet", "条件未满足"]],
    DoraGift: [["Affordable", "已交谈 · 有花蜜"], ["Unaffordable", "已交谈 · 无花蜜"], ["Ineligible", "未交谈 · 有花蜜"]],
    MysteryGarden: [["Seeded", "已种植 · 生长中"], ["Harvestable", "已种植 · 可收获"]],
    F_Combat01: [["Combat", "固定敌人"], ["BoonReady", "可准备祝福"], ["DoorReady", "可准备门"]],
    RoomBoundary: [
      ["HandoffBefore", "换房前 · 四席存活"], ["HandoffAfter", "换房后 · 独立准备"],
      ["HandoffGuestDown", "换房前 · 来宾倒地"], ["HandoffPrimaryDown", "换房前 · 主位倒地"],
    ],
    NightBoundary: [["DepartureReady", "待出发"], ["Departed", "出发后 · 独立准备"], ["Returned", "返营房间 · 独立准备"]],
    Campaign: [["none", "原版新游戏"]],
    Guardian: ["Hecate", "Scylla", "Cerberus", "Chronos", "Polyphemus", "Eris", "Prometheus", "Typhon"]
      .map((name) => [name, name]),
  };
  const boundaryStates = {
    starting: "等待权威确认", ready: "准备条件已确认", pending: "等待目标房间确认",
    committed: "同一夜已提交目标房间", rejected: "派发被拒绝", failed: "派发失败",
  };
  const boundarySources = {
    "independent-seed": "独立准备四席生命与祝福", "direct-start": "独立加载原版房间",
    "prepared-hub": "独立准备返营房间", "stock-door": "原版出口派发",
  };
  const nightPhases = { hub: "营地", active: "进行中", retired: "已结束", transition: "切换中" };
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
  let lastHub = "";

  function node(tag, text) {
    const item = document.createElement(tag);
    if (text !== undefined) item.textContent = text;
    return item;
  }

  function truth(value) {
    return value === "true" ? "是" : value === "false" ? "否" : missing;
  }

  function heroFacts(hero) {
    return [["生命", hero?.hp], ["存活", aliveText(hero?.alive, hero?.hp)], ["持有的波塞冬祝福", heldBoonsText(hero)]];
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
        ["角色 ID", player.actor === "none" ? "尚无绑定角色" : player.actor], ...heroFacts(player.hero),
        ["输入绑定", truth(player.inputBound)], ["可输入", truth(player.eligible)],
        ...(player.reason ? [["绑定状态", {
          "guest dead for this night": "本夜已阵亡", "guest down in this room": "本房倒地",
        }[player.reason] || player.reason]] : []),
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

  function hubCard(title, fields) {
    const card = node("article");
    card.className = "player";
    const detail = node("dl");
    facts(detail, fields);
    card.append(node("h3", title), detail);
    return card;
  }

  function drawBoundary(selected, writable) {
    const preset = selected?.preset;
    el("stageBoundary").hidden = !["RoomBoundary", "NightBoundary"].includes(preset);
    const boundary = selected?.boundary || {};
    const before = selected?.before || {};
    const beforeRoom = before.room || {};
    const arrival = selected?.arrival || {};
    el("stageBefore").hidden = !beforeRoom.boundaryBefore;
    el("stageArrival").hidden = !arrival.id;
    el("stageHandoff").hidden = preset !== "RoomBoundary" || selected.variant === "HandoffAfter";
    el("stageHandoff").disabled = !writable || !selected?.canAct || boundary.handoffReady !== "true";
    facts(el("stageBoundaryFacts"), [
      ["准备条件", variants[preset]?.find(([value]) => value === selected.variant)?.[1]],
      ["依据", boundarySources[boundary.basis]], ["确认状态", boundaryStates[boundary.state] || "等待权威确认"],
      ...(boundary.reviveSeat && boundary.reviveSeat !== "none" ? [["倒地场景席位", boundary.reviveSeat]] : []),
      ...(boundary.waitingSurvivor === "true" ? [["准备要求", "连接一个来宾席位并等待角色与输入绑定"]] : []),
      ...(boundary.revival && boundary.revival !== "none" ? [["复起读回",
        { waiting: "等待角色绑定", confirmed: "已确认 1 生命、原上限及祝福", unconfirmed: "首次读数未确认复起" }[boundary.revival]]] : []),
      ...(boundary.door && boundary.door !== "none" ? [["原版出口", boundary.door]] : []),
      ...(boundary.departureDoor && boundary.departureDoor !== "none" ? [["出发门", boundary.departureDoor]] : []),
      ...(boundary.reason ? [["原因", boundary.reason]] : []),
    ]);
    facts(el("stageBeforeRoom"), [
      ["地图", beforeRoom.boundaryBefore], ["房间编号", beforeRoom.instance],
      ["载入世代", beforeRoom.mapGeneration], ["夜次编号", beforeRoom.nightGeneration],
    ]);
    el("stageBeforeHeroes").replaceChildren(...(before.heroes || []).map((hero) =>
      hubCard("席位 " + hero.seat, [["连接", truth(hero.connected)], ["角色 ID", hero.id], ...heroFacts(hero)])));
    facts(el("stageArrivalHero"), [
      ["席位", arrival.seat], ["连接", truth(arrival.connected)], ["角色 ID", arrival.id], ...heroFacts(arrival),
    ]);
  }

  function drawHub(selected, connected, writable) {
    const rows = selected?.hub || [];
    const summary = selected?.summary || {};
    const generation = summary.mapGeneration;
    const hub = summary.map === "Hub_Main";
    const ready = writable && selected?.canAct && summary.roomReady === "true";
    const players = selected?.players || [];
    const walletResults = players.map((player) => player.walletResult);
    const questSelect = el("stageQuestName");
    const previousQuest = questSelect.value;
    const catalog = rows.filter((row) => row.hubQuest);
    options(questSelect, catalog.map((row) => [row.hubQuest, row.hubQuest]));
    if (!catalog.some((row) => row.hubQuest === previousQuest) && catalog.some((row) => row.hubQuest === "QuestUnlockMoros")) {
      questSelect.value = "QuestUnlockMoros";
    }
    const questName = questSelect.value;
    const key = JSON.stringify([selected?.id, selected?.preset, selected?.quest, questName, rows, walletResults,
      players.map((player) => [player.requestedSeat, player.name, player.connection]), connected, ready, generation, summary.instance, summary.questReady]);
    if (key === lastHub) return;
    lastHub = key;

    function button(label, op, args, enabled = ready) {
      const control = playerButton(label, () => action(op, { ...args, generation }));
      control.disabled = !enabled;
      return control;
    }

    const quest = catalog.find((row) => row.hubQuest === questName);
    const stock = selected?.quest?.find((row) => row.quest === questName);
    el("stageQuest").hidden = !hub || !quest;
    facts(el("stageQuestData"), [
      ["原版状态", quest?.status || stock?.status], ["结算状态", quest?.state], ["请求编号", quest?.request],
      ["说明", quest?.reason], ["资源", quest?.resource || stock?.reward], ["奖励数量", quest?.amount || stock?.amount],
      ...(stock ? [
        ["原版预言清单", truth(stock.logPresent)], ["完成条件", truth(stock.completeEligible)],
        ["原版主角余额", stock.wallet], ["累计获得", stock.lifetimeGained], ["本局获得", stock.runGained],
      ] : []),
    ]);
    const questActions = [];
    if (quest) {
      if (["Hub_Main", "QuestUnlockMoros"].includes(selected.preset)) {
        questActions.push(button("由隔离权威领取", "quest-cash-out", { quest: questName }));
      }
      for (const player of players) {
        const seat = String(player.requestedSeat);
        if (!connected.includes(seat)) continue;
        questActions.push(button("由席位 " + seat + " 领取", "quest-claim",
          { seat, quest: questName, scope: summary.instance, connection: player.connection }));
      }
    }
    el("stageQuestActions").replaceChildren(...questActions);
    el("stageQuestCredits").replaceChildren(...(quest ? players : []).map((player) => {
      const seat = String(player.requestedSeat);
      const credit = rows.find((row) => row.hubQuestCredit === questName && row.seat === seat);
      const wallet = rows.find((row) => row.hubWallet === seat && row.resource === quest.resource);
      const proximity = stock && rows.find((row) => row.hubProximity === seat);
      return hubCard("席位 " + seat + (player.name ? " · " + player.name : ""), [
        ...(proximity ? [["距预言清单", proximity.distance], ["在交互范围内", truth(proximity.inRange)]] : []),
        ["当前余额", wallet?.balance ?? wallet?.reason], ["到账状态", credit?.status],
        ...(credit ? [["到账资源", credit.resources], ["事件", credit.event]] : []),
      ]);
    }));

    const fixture = rows.find((row) => row.giftFixture);
    const gift = rows.find((row) => row.hubGift);
    el("stageHubWallet").hidden = !hub || (!fixture && !gift);
    facts(el("stageGiftFixture"), [
      ...(fixture ? [["朵拉场景就绪", truth(fixture.ready)], ["已与朵拉交谈", truth(fixture.priorUse)],
        ["访客初始花蜜", fixture.initialGuestBalance], ["目标对象", fixture.target]] : []),
      ["送礼剧情已记录", truth(gift?.conversationRecorded)], ["纪念品已解锁", truth(gift?.keepsakeUnlocked)],
    ]);
    el("stageWallets").replaceChildren(...players.map((player) => {
      const seat = String(player.requestedSeat);
      const balances = rows.filter((row) => row.hubWallet === seat);
      const spend = rows.find((row) => row.hubSpend === seat);
      const result = player.walletResult;
      const proximity = fixture && rows.find((row) => row.hubProximity === seat);
      const card = hubCard("席位 " + seat + (player.name ? " · " + player.name : ""), [
        ["钱包", balances[0]?.owner === "stock" ? "原版主角" : balances.length ? "访客" : missing],
        ...balances.map((row) => [row.resource, row.balance ?? row.reason]),
        ...(proximity ? [["距朵拉", proximity.distance], ["在送礼范围内", truth(proximity.inRange)]] : []),
        ...(result ? [["请求结果", result.status], ["报价编号", result.quote], ["报价成本", result.cost],
          ["报价时余额", result.balance], ["目标", result.target], ["说明", result.reason]] : []),
        ...(spend ? [["付款状态", spend.status], ["付款席位", seat], ["扣款", spend.cost], ["送礼已记录", truth(spend.giftRecorded)],
          ["对话已记录", truth(spend.conversationRecorded)], ["纪念品已解锁", truth(spend.keepsakeUnlocked)], ["说明", spend.reason]] : []),
      ]);
      const allowed = ready && connected.includes(seat) && balances.some((row) => row.owner === "guest");
      if (balances.some((row) => row.owner === "guest")) {
        const args = { seat, action: "gift:dora-first", connection: player.connection };
        card.append(button("获取朵拉礼物报价", "wallet-quote", args, allowed));
        if (result?.status === "quoted" && result.quote) {
          card.append(button("按此报价送礼", "wallet-spend", { ...args, quote: result.quote }, allowed));
        }
      }
      return card;
    }));

    const plots = rows.filter((row) => row.gardenPlot);
    el("stageGarden").hidden = !hub || !plots.length;
    el("stageGardenPlots").replaceChildren(...plots.map((plot) => {
      const id = plot.gardenPlot;
      const related = rows.filter((row) => row.gardenOutcome === id || row.gardenCredit === id);
      const card = hubCard("地块 " + id, [
        ["状态", plot.state], ["已成熟", truth(plot.ready)], ["种子", plot.seed], ["种植序号", plot.serial],
        ["事件", plot.eventId], ["分配依据", plot.basis], ["请求编号", plot.request], ["说明", plot.reason],
        ...related.flatMap((row) => row.gardenOutcome ? [
          ["席位 " + row.seat + " · 随机结果", [row.crop, row.resources].filter(Boolean).join(" · ")],
          ...(row.bonusWon !== undefined || row.bonusState ? [["额外种子",
            [row.bonusState || truth(row.bonusWon), row.bonusSeed, row.bonusChance].filter(Boolean).join(" · ")]] : []),
        ] : [["席位 " + row.seat + " · 实际到账", row.status + " · " + row.resources]]),
      ]);
      if (selected.preset === "MysteryGarden") {
        const args = { plot: id, scope: plot.serial || "0" };
        card.append(button("种植神秘种子", "garden-plant", args, ready && plot.state === "empty"),
          button("收获", "garden-harvest", args, ready && plot.ready === "true"));
      }
      return card;
    }));
  }

  function drawGuardian(selected, writable) {
    const panel = el("stageGuardian");
    panel.hidden = selected?.preset !== "Guardian";
    if (panel.hidden) return;
    const { world = {}, offers = [], facts: rows = [], acks = [] } = selected.guardian || {};
    facts(el("stageGuardianFacts"), [
      ["原版房间", world.map], ["原版遭遇", world.encounter], ["遭遇状态", world.encounterState],
      ["波次", world.wave], ["共享生命", world.groupHealth && world.groupHealth + "/" + world.groupMaxHealth],
      ["演出", world.screen], ["当前对话", world.dialogue],
      ["等待输入", world.waiter], ["原因", world.reason],
      ...rows.filter((row) => row.kind === "blocked").map((row) => [row.key, row.value]),
    ]);
    const blocked = new Map(rows.filter((row) => row.kind === "blockedEnemy").map((row) => [row.id, row.value]));
    el("stageGuardianActors").replaceChildren(...rows.filter((row) => row.kind === "actor").map((row) =>
      node("li", [row.key + " #" + row.id, row.hp && "HP " + row.hp + "/" + (row.maxHp || missing),
        row.phase && "阶段 " + row.phase, row.stage && "AI " + row.stage, blocked.get(row.id)].filter(Boolean).join(" · "))));
    const action = el("stageGuardianAction");
    action.querySelector("button").disabled = !writable || world.scoped !== "true" || !offers.length;
    options(el("stageGuardianOffer"), offers.map((offer) => [offer.guardianOffer,
      [offer.kind, offer.key, offer.targetName, offer.targetId, offer.method].filter(Boolean).join(" · ")]));
    const receipts = el("stageGuardianReceipts");
    receipts.hidden = !acks.length;
    receipts.textContent = acks.map((ack) =>
      [ack.guardianAck, ack.state, ack.kind, ack.key, ack.reason,
        ack.workerReturned && "原版回调返回 " + ack.workerReturned + "/" + (ack.workerStarted || "0"),
        ack.observedLine && "已读回台词 " + ack.observedLine,
        ack.screenClosed === "true" && "演出已关闭"].filter(Boolean).join(" · ")).join("\n");
  }

  function render() {
    const selected = view?.id === el("stageSelect").value ? view : null;
    const summary = selected?.summary || {};
    const campaign = selected?.preset === "Campaign";
    const automated = campaign && selected.campaignRun?.status !== "none";
    const writable = !readOnly && !sending && !automated;
    const polling = Boolean(selected?.canAct);
    const state = selected?.state;
    const players = selected?.players || [];
    const doors = selected?.doors || [];
    const connected = players.filter((player) => player.managed === "joined" && player.connected === "true"
      && player.assigned === String(player.requestedSeat) && player.name === player.requestedName).map((player) => player.assigned);
    el("stagePrepare").querySelector("button").disabled = readOnly || sending;
    el("stageStart").disabled = !writable || state !== "staged";
    el("stageStop").disabled = readOnly || sending || !["starting", "unconfirmed", "running", "ready"].includes(state);
    el("stageConnectAll").disabled = !writable || !polling || players.every((player) => player.connected === "true");
    el("stagePlayersPanel").hidden = !players.length;
    options(el("stageInputSeat"), connected.map((seat) => [seat, "席位 " + seat]));
    for (const control of el("stageInput").elements) control.disabled = !writable || !connected.length;
    drawPlayers(players, writable && polling);
    drawBoundary(selected, writable);
    el("stageWorld").hidden = !polling || campaign || selected?.preset === "Guardian";
    el("stageKill").disabled = !writable || !polling || summary.scopedEnv !== "true" || !/^\d+$/.test(summary.mapGeneration);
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
    drawHub(selected, connected, writable);
    drawGuardian(selected, writable && polling);
    el("stageCampaignRun").querySelector("button").disabled = readOnly || sending;
    const campaignReport = el("stageCampaignReport");
    campaignReport.hidden = !automated;
    campaignReport.textContent = automated ? selected.campaignRun?.summary || selected.campaignRun?.status || "" : "";
    const campaignAction = el("stageCampaignAction");
    const offers = selected?.campaign?.offers || [];
    campaignAction.hidden = !campaign || automated;
    campaignAction.querySelector("button").disabled = !writable || !polling || !offers.length;
    options(el("stageCampaignOffer"), offers.map((offer) => [offer.campaignOffer,
      [offer.kind, offer.key, offer.method === "encounter" ? "持续清场" : null,
        offer.traitName, offer.purpose === "arachneCocoon" ? "#" + offer.id : null]
        .filter(Boolean).join(" · ")]));
    const campaignReceipts = el("stageCampaignReceipts");
    campaignReceipts.hidden = !campaign;
    const slottedSpell = selected?.campaign?.facts?.find((fact) => fact.kind === "spell" && fact.acquired === "true");
    campaignReceipts.textContent = (selected?.campaign?.acks || []).map((ack) =>
      [ack.campaignAck, ack.state, ack.kind, ack.key, ack.reason, ack.traitName,
        ack.method === "encounter" ? `批次 ${ack.batches} · 击杀 ${ack.deaths} · 盾甲结算 ${ack.armorSteps}` : null,
        ack.reason === "stock_cocoon_direct_broken" ? "#" + ack.sourceId : null,
        ["stock_cocoon_broken", "stock_cocoon_break_observed"].includes(ack.reason) ? "#" + ack.targetId : null]
        .filter(Boolean).join(" · "))
      .concat(slottedSpell ? ["当前咒语 · " + slottedSpell.key + " · " + slottedSpell.value] : []).join("\n");
    facts(el("stageSummary"), [
      ["状态", states[state] || state], ["预设", selected?.preset], ["初始条件", selected?.variant],
      ["场景来源", summary.scene || (state === "staged" ? "原版权威包" : missing)],
      ["地图", summary.map], ["房间编号", summary.instance],
      ["载入世代", summary.mapGeneration], ["禁用存读档", truth(summary.saveDisabled)],
      ["夜次状态", nightPhases[selected?.night?.night]], ["夜次编号", selected?.night?.generation],
      ["房间就绪", truth(summary.roomReady)], ["四席就绪", truth(summary.partyReady)],
      ...(summary.combatState === "DoorReady" ? [["可准备场景门", truth(summary.doorReady)]] : []),
      ...(summary.combatState === "BoonReady" ? [["可准备场景祝福", truth(summary.boonReady)]] : []),
      ...(summary.gardenState && summary.gardenState !== "none" ? [
        ["花园场景就绪", truth(summary.gardenReady)], ["花园席位已记录", truth(summary.gardenCaptured)],
      ] : []),
      ["待处理命令", selected?.queued ? "有" : selected ? "无" : missing],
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
    const creates = op === "prepare" || op === "campaign-run";
    const id = creates ? values.id : previous;
    if (sending || readOnly || !id) return;
    sending = true;
    render();
    try {
      const result = await request("/api/stage/action", { ...values, op, id }, "POST");
      if (previous === select.value) {
        notify(result.message);
        if (creates) await list(id);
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
    el("stageVariantLabel").hidden = preset === "Hub_Main" || preset === "Campaign";
  }

  function submit(id, handler) {
    el(id).addEventListener("submit", (event) => {
      event.preventDefault();
      handler(formValues(event.currentTarget));
    });
  }

  el("stagePreset").addEventListener("change", presetChanged);
  el("stageQuestName").addEventListener("change", render);
  el("stageSelect").addEventListener("change", () => { notify(""); render(); refresh(); });
  el("showStages").addEventListener("click", () => list());
  el("stageStart").addEventListener("click", () => action("start"));
  el("stageStop").addEventListener("click", () => action("stop"));
  el("stageConnectAll").addEventListener("click", () => action("connect", { seat: "all" }));
  el("stageKill").addEventListener("click", () => action("kill-all", { generation: view?.summary?.mapGeneration }));
  el("stageHandoff").addEventListener("click", () => action("handoff", { generation: view?.summary?.mapGeneration }));
  el("stageInputZero").addEventListener("click", () => action("input", {
    seat: el("stageInputSeat").value, x: "0", y: "0", actions: "",
  }));
  submit("stageSelectForm", () => list());
  submit("stagePrepare", (values) => action("prepare", values));
  submit("stageCampaignRun", (values) => action("campaign-run", { ...values, rooms: values.rooms || "" }));
  submit("stageCampaignAction", (values) => action("campaign", {
    token: values.token, generation: view?.campaign?.world?.generation,
    request: "w" + crypto.randomUUID().replaceAll("-", ""),
  }));
  submit("stageGuardianAction", (values) => action("guardian", {
    token: values.token, generation: view?.guardian?.world?.generation,
    request: "w" + crypto.randomUUID().replaceAll("-", ""),
  }));
  submit("stageInput", (values) => action("input", values));
  for (const form of document.querySelectorAll("[data-stage-action]")) {
    submit(form.id, (values) => action(form.dataset.stageAction, { ...values, generation: view?.summary?.mapGeneration }));
  }
  presetChanged();
  setInterval(() => { if (!el("stages").hidden) refresh(); }, 1200);
})();
