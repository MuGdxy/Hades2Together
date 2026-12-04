-- Self-contained Chinese HTML/CSS/JS ops panel for the authority built-in HTTP server (D055).
-- Zero external CDN dependencies. Returns the complete HTML document string.

local UI = {}

UI.HTML = [===[<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Hades2Together 权威运维面板</title>
  <style>
    :root {
      --bg: #0f131a;
      --panel: #171d27;
      --panel-2: #1d2532;
      --border: #2a3444;
      --text: #e6edf5;
      --muted: #93a1b5;
      --accent: #63b3ed;
      --ok: #48bb78;
      --warn: #ecc94b;
      --err: #f56565;
      --mono: ui-monospace, SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: system-ui, -apple-system, "Segoe UI", "Microsoft YaHei", sans-serif;
      background: var(--bg);
      color: var(--text);
      line-height: 1.45;
    }
    header {
      background: var(--panel);
      border-bottom: 1px solid var(--border);
      padding: 12px 20px;
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
    }
    header h1 {
      margin: 0;
      font-size: 18px;
      font-weight: 600;
    }
    header h1 small {
      color: var(--muted);
      font-weight: 400;
      font-size: 13px;
      margin-left: 8px;
    }
    .toolbar {
      display: flex;
      align-items: center;
      gap: 10px;
      font-size: 13px;
      color: var(--muted);
    }
    main {
      max-width: 1380px;
      margin: 0 auto;
      padding: 16px 20px 32px;
      display: flex;
      flex-direction: column;
      gap: 16px;
    }
    .summary {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(185px, 1fr));
      gap: 12px;
    }
    .stat {
      background: var(--panel);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 10px 14px;
    }
    .stat span {
      display: block;
      font-size: 12px;
      color: var(--muted);
      margin-bottom: 4px;
    }
    .stat strong {
      font-size: 15px;
      font-weight: 600;
      word-break: break-all;
    }
    .grid {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(380px, 1fr));
      gap: 14px;
    }
    .panel {
      background: var(--panel);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 14px 16px;
    }
    .panel h2 {
      margin: 0 0 10px;
      font-size: 15px;
      font-weight: 600;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
    }
    .cards {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(270px, 1fr));
      gap: 12px;
    }
    .card {
      background: var(--panel-2);
      border: 1px solid var(--border);
      border-radius: 6px;
      padding: 10px 12px;
    }
    .card-head {
      display: flex;
      justify-content: space-between;
      align-items: center;
      margin-bottom: 8px;
      gap: 8px;
    }
    .card-title { font-weight: 600; font-size: 14px; }
    .badge {
      display: inline-block;
      padding: 2px 8px;
      border-radius: 999px;
      font-size: 12px;
      font-weight: 600;
      border: 1px solid transparent;
    }
    .badge.ok { color: var(--ok); border-color: rgba(72,187,120,0.4); background: rgba(72,187,120,0.12); }
    .badge.warn { color: var(--warn); border-color: rgba(236,201,75,0.4); background: rgba(236,201,75,0.12); }
    .badge.err { color: var(--err); border-color: rgba(245,101,101,0.4); background: rgba(245,101,101,0.12); }
    .badge.muted { color: var(--muted); border-color: var(--border); background: rgba(255,255,255,0.03); }
    dl {
      margin: 0;
      display: grid;
      grid-template-columns: auto 1fr;
      gap: 4px 10px;
      font-size: 12.5px;
    }
    dt { color: var(--muted); white-space: nowrap; }
    dd { margin: 0; font-family: var(--mono); word-break: break-word; }
    .row {
      display: flex;
      flex-wrap: wrap;
      gap: 8px;
      align-items: center;
      margin-bottom: 8px;
    }
    input, select, button {
      font: inherit;
      font-size: 13px;
      border-radius: 6px;
      border: 1px solid var(--border);
      background: var(--panel-2);
      color: var(--text);
      padding: 6px 10px;
    }
    input[type="text"] { min-width: 220px; flex: 1; font-family: var(--mono); }
    button {
      cursor: pointer;
      background: #233044;
      border-color: #344763;
      transition: background 0.12s ease;
    }
    button:hover { background: #2c3d57; }
    button.primary { background: #2b6cb0; border-color: #3182ce; }
    button.primary:hover { background: #3182ce; }
    button.danger { background: #632328; border-color: #9b2c2c; }
    button.danger:hover { background: #7b2c32; }
    button.sm { padding: 3px 8px; font-size: 12px; }
    pre {
      margin: 0;
      padding: 10px;
      border-radius: 6px;
      background: #0b0e14;
      border: 1px solid var(--border);
      font-family: var(--mono);
      font-size: 12px;
      overflow: auto;
      max-height: 260px;
      white-space: pre-wrap;
      word-break: break-word;
    }
    .err-banner {
      background: rgba(245,101,101,0.14);
      border: 1px solid rgba(245,101,101,0.45);
      color: #feb2b2;
      border-radius: 6px;
      padding: 8px 12px;
      font-size: 13px;
    }
    .muted-text { color: var(--muted); font-size: 12.5px; }
    details summary { cursor: pointer; font-weight: 600; font-size: 14px; }
  </style>
</head>
<body>
  <header>
    <h1>Hades2Together <small>权威进程内置运维面板（D055）</small></h1>
    <div class="toolbar">
      <span id="connState" class="badge muted">连接中…</span>
      <label><input type="checkbox" id="autoPoll" checked> 自动刷新 (1s)</label>
      <button type="button" id="refreshBtn" class="sm">立即刷新</button>
    </div>
  </header>
  <main>
    <div id="errBanner" class="err-banner" hidden></div>
    <section class="summary">
      <div class="stat"><span>权威角色与席位</span><strong id="sumRole">—</strong></div>
      <div class="stat"><span>当前房间 / 地图</span><strong id="sumRoom">—</strong></div>
      <div class="stat"><span>夜阶段 / 世代</span><strong id="sumNight">—</strong></div>
      <div class="stat"><span>版本 / 热更新</span><strong id="sumBuild">—</strong></div>
      <div class="stat"><span>内置 HTTP 服务</span><strong id="sumWeb">—</strong></div>
      <div class="stat"><span>跨图投票配置</span><strong id="sumVoteCfg">—</strong></div>
    </section>

    <section class="panel">
      <h2>运维指令（与 CLI 同函数，D037）</h2>
      <div class="row">
        <button type="button" class="cmd-btn" data-cmd="status">status</button>
        <button type="button" class="cmd-btn" data-cmd="player list">player list</button>
        <button type="button" class="cmd-btn" data-cmd="scale status">scale status</button>
        <button type="button" class="cmd-btn" data-cmd="exit status">exit status</button>
        <button type="button" class="cmd-btn" data-cmd="h2tsave status">h2tsave status</button>
        <button type="button" class="cmd-btn" data-cmd="h2tsave digests">h2tsave digests</button>
        <button type="button" class="cmd-btn" data-cmd="seatctx status">seatctx status</button>
        <button type="button" class="cmd-btn" data-cmd="story status">story status</button>
        <button type="button" class="cmd-btn" data-cmd="config">config</button>
        <button type="button" class="cmd-btn" data-cmd="help">help</button>
      </div>
      <div class="row">
        <label>席位 <input type="number" id="opSeat" min="1" max="16" value="1" style="width:68px"></label>
        <button type="button" id="exitStartBtn">exit start</button>
        <button type="button" id="exitConfirmBtn">exit confirm</button>
        <button type="button" id="exitCancelBtn">exit cancel</button>
        <span style="width:12px"></span>
        <input type="text" id="playerNameInput" placeholder="玩家名（留空自动命名）" style="max-width:190px;min-width:120px">
        <button type="button" id="playerAddBtn">player add</button>
      </div>
      <form id="cmdForm" class="row">
        <input type="text" id="cmdInput" placeholder="输入合法运维指令，如：scale status / config exitVoteSeconds / player remove 2" autocomplete="off">
        <button type="submit" class="primary">执行</button>
      </form>
      <pre id="cmdOutput">尚未执行指令。</pre>
    </section>

    <section class="panel">
      <h2>Steam 好友联机与 SDR 中继（D108） <span id="steamBadge" class="badge muted">检测中…</span></h2>
      <div class="row">
        <select id="steamLobbyType">
          <option value="friends_only">仅好友可加入 (friends_only)</option>
          <option value="private">仅受邀可加入 (private)</option>
          <option value="public">公开房间 (public)</option>
        </select>
        <button type="button" id="steamCreateBtn" class="primary">创建好友房</button>
        <button type="button" id="steamInviteBtn">邀请 Steam 好友</button>
        <button type="button" id="steamLeaveBtn" class="danger">离开房间</button>
        <button type="button" id="steamRelayBtn">初始化 SDR 中继</button>
      </div>
      <div class="row">
        <input type="text" id="steamJoinLobbyInput" placeholder="输入 Steam Lobby ID（如 109775241...）加入好友房">
        <button type="button" id="steamJoinBtn">加入 Lobby</button>
      </div>
      <dl id="steamDl"></dl>
      <pre id="steamOut" style="margin-top:8px;max-height:110px" hidden></pre>
    </section>

    <section class="panel">
      <h2>在线席位与名册 <span id="seatCount" class="muted-text"></span></h2>
      <div id="seatsWrap" class="cards"><p class="muted-text">等待读取…</p></div>
    </section>

    <div class="grid">
      <section class="panel">
        <h2>进房屏障 (roomSync)</h2>
        <dl id="roomSyncDl"></dl>
      </section>
      <section class="panel">
        <h2>跨图投票 (exitVote)</h2>
        <dl id="exitVoteDl"></dl>
      </section>
      <section class="panel">
        <h2>难度缩放 (scale)</h2>
        <dl id="scaleDl"></dl>
        <pre id="scaleRows" style="margin-top:8px;max-height:140px" hidden></pre>
      </section>
      <section class="panel">
        <h2>席位上下文 (seatContext)</h2>
        <dl id="seatCtxDl"></dl>
      </section>
      <section class="panel">
        <h2>十字路口本地模式 (hubLocal)</h2>
        <dl id="hubLocalDl"></dl>
      </section>
      <section class="panel">
        <h2>故事状态 (story)</h2>
        <pre id="storyPre">—</pre>
      </section>
      <section class="panel">
        <h2>自动保存 (h2tSave)</h2>
        <dl id="saveDl"></dl>
      </section>
      <section class="panel">
        <h2>个人闭包 (closure)</h2>
        <pre id="closurePre">—</pre>
      </section>
    </div>

    <details class="panel">
      <summary>原始 /api/status JSON</summary>
      <pre id="rawJson" style="margin-top:10px;max-height:360px">等待读取…</pre>
    </details>
  </main>

  <script>
  (function () {
    "use strict";
    const $ = (id) => document.getElementById(id);
    const presenceText = { online: "在线", suspect: "疑似掉线", offline: "离线" };
    const presenceCls = { online: "ok", suspect: "warn", offline: "err" };
    let timer = null;
    let inFlight = false;

    function el(tag, text, cls) {
      const node = document.createElement(tag);
      if (text !== undefined && text !== null) node.textContent = String(text);
      if (cls) node.className = cls;
      return node;
    }

    function setDl(id, pairs) {
      const dl = $(id);
      const nodes = [];
      for (const [k, v] of pairs) {
        if (v === undefined || v === null || v === "") continue;
        nodes.push(el("dt", k), el("dd", typeof v === "object" ? JSON.stringify(v) : String(v)));
      }
      if (!nodes.length) nodes.push(el("dt", "状态"), el("dd", "暂无数据"));
      dl.replaceChildren(...nodes);
    }

    function fmtNum(v, digits) {
      if (typeof v !== "number") return "—";
      return digits !== undefined ? v.toFixed(digits) : String(v);
    }

    function renderSeats(data) {
      const seats = Array.isArray(data.seats) ? data.seats : [];
      $("seatCount").textContent = "在线 " + (data.onlineCount ?? 0) + " / 名册 " + seats.length + " / 上限 " + (data.maxPlayers ?? "?");
      if (!seats.length) {
        $("seatsWrap").replaceChildren(el("p", "当前名册为空。", "muted-text"));
        return;
      }
      const cards = seats.map((s) => {
        const card = el("div", "", "card");
        const head = el("div", "", "card-head");
        const title = "席 " + s.seat + " · " + (s.name || "?");
        head.appendChild(el("span", title, "card-title"));
        const p = s.presence || {};
        const pState = p.state || (s.online ? "online" : "offline");
        const badgeText = (presenceText[pState] || pState) + (p.reason ? " (" + p.reason + ")" : "");
        head.appendChild(el("span", badgeText, "badge " + (presenceCls[pState] || "muted")));
        card.appendChild(head);

        const dl = el("dl");
        const net = s.net || {};
        const hero = s.hero || {};
        const rows = [
          ["连接代际", s.connectionGeneration],
          ["心跳间隔", p.gap !== undefined && p.gap !== null ? fmtNum(p.gap, 2) + "s (max " + fmtNum(p.maxGap, 2) + "s, 转 " + (p.transitions ?? 0) + ")" : "未收到流"],
          ["网络/Ack", net.conn !== undefined ? "conn=" + net.conn + " seq=" + (net.seq ?? 0) + " ack=" + (net.ack ?? "none") + " pending=" + (net.pending ?? 0) : "未连接"],
          ["角色 ID", hero.id ?? "未绑定"],
          ["生命 HP", hero.hp !== undefined ? hero.hp + " / " + (hero.maxHp ?? "?") + (hero.down ? " [倒地]" : "") : "—"],
          ["坐标", hero.x !== undefined ? hero.x + ", " + hero.y : "—"],
          ["输入状态", (hero.inputStatus ?? "—") + (hero.appliedSeq !== undefined ? " (appliedSeq=" + hero.appliedSeq + ")" : "")],
        ];
        for (const [k, v] of rows) {
          dl.append(el("dt", k), el("dd", v === undefined || v === null ? "—" : String(v)));
        }
        card.appendChild(dl);

        const actions = el("div", "", "row");
        actions.style.marginTop = "8px";
        actions.style.marginBottom = "0";
        const useBtn = el("button", "设为操作席", "sm");
        useBtn.type = "button";
        useBtn.addEventListener("click", () => { $("opSeat").value = String(s.seat); });
        actions.appendChild(useBtn);
        if (s.online) {
          const rmBtn = el("button", "踢下线", "sm danger");
          rmBtn.type = "button";
          rmBtn.addEventListener("click", () => runCmd("player remove " + s.seat));
          actions.appendChild(rmBtn);
        } else {
          const addBtn = el("button", "按原名加入", "sm");
          addBtn.type = "button";
          addBtn.addEventListener("click", () => runCmd("player add " + s.name));
          actions.appendChild(addBtn);
        }
        card.appendChild(actions);
        return card;
      });
      $("seatsWrap").replaceChildren(...cards);
    }

    function render(data) {
      const night = data.night || {};
      const room = data.room || {};
      const build = data.build || {};
      const web = data.authWeb || {};
      const cfg = data.config || {};

      $("sumRole").textContent = (data.role || "?") + " (在线 " + (data.onlineCount ?? 0) + "/" + (data.maxPlayers ?? "?") + ", 代表席 " + (data.representativeSeat ?? "无") + ")";
      $("sumRoom").textContent = (room.name || night.room || "none") + (room.id ? " #" + room.id : "");
      $("sumNight").textContent = (night.phase || "?") + " · gen=" + (night.generation ?? "-") + " / rGen=" + (night.roomGeneration ?? "-");
      $("sumBuild").textContent = "v" + (build.version || "?") + (build.commit ? " (" + String(build.commit).slice(0, 12) + ")" : "") + " · reload=" + (build.reloadGeneration ?? 0);
      $("sumWeb").textContent = (web.state || "?") + " " + (web.bind || "") + ":" + (web.port ?? "-") + " (req=" + (web.requests ?? 0) + " err=" + (web.errors ?? 0) + ")";
      const ev = data.exitVote || {};
      $("sumVoteCfg").textContent = "exitVoteSeconds=" + (ev.exitVoteSeconds ?? cfg.exitVoteSeconds ?? "?") + "s (当前: " + (ev.phase || "idle") + ")";

      renderSeats(data);

      const sm = data.steam || {};
      const smAvail = sm.available === true;
      $("steamBadge").textContent = smAvail ? ("已就绪 · " + (sm.state || "idle")) : "未检测到 Steam（TCP 正常可用）";
      $("steamBadge").className = "badge " + (smAvail ? (sm.lobbyId ? "ok" : "warn") : "muted");
      const smRelay = sm.relay || {};
      const smMembers = Array.isArray(sm.members) ? sm.members.map((m) => (m.name || m.steamId64 || "?") + (m.owner ? " [房主]" : "")).join(", ") : "";
      setDl("steamDl", [
        ["Steam 可用性", smAvail ? "已登录" : "未登录 / 离线模式（自动退化为本地 TCP）"],
        ["本机账号", sm.user ? ((sm.user.name || "") + " (" + (sm.user.steamId64 || "") + ")") : "—"],
        ["Lobby ID / 角色", sm.lobbyId ? (sm.lobbyId + " (" + (sm.role || "-") + ", " + (sm.lobbyType || "-") + ")") : "尚未创建或加入"],
        ["SDR 中继状态", (smRelay.status || "unavailable") + (smRelay.debug ? " — " + smRelay.debug : "")],
        ["P2P 监听 / 好友连接", (sm.listening ? ("监听 vport=" + (sm.virtualPort ?? 0)) : "未监听") + " · Steam 连接数=" + (sm.steamPeers ?? 0)],
        ["房间成员", smMembers || "无"],
        ["最近错误", sm.lastError || sm.listenerError || "无"],
      ]);

      const rs = data.roomSync || {};
      setDl("roomSyncDl", [
        ["阶段", rs.phase],
        ["房间 / 实例", (rs.room || "none") + (rs.inst ? " #" + rs.inst : "")],
        ["等待席位", Array.isArray(rs.wait) && rs.wait.length ? rs.wait.join(", ") : "无"],
        ["holds / reason", (rs.holds ?? 0) + " / " + (rs.reason || "none")],
        ["超时配置", "timeout=" + (rs.timeoutSeconds ?? cfg.roomSyncTimeout ?? "?") + "s, idle=" + (rs.idleSeconds ?? cfg.roomSyncIdleSeconds ?? "?") + "s"],
        ["原始行", rs.line],
      ]);

      setDl("exitVoteDl", [
        ["阶段", ev.phase],
        ["配置 exitVoteSeconds", (ev.exitVoteSeconds ?? "?") + "s"],
        ["当前投票", ev.vote ? ("#" + ev.vote.id + " door=" + ev.vote.door + " 发起=" + ev.vote.initiator + " 剩余=" + fmtNum(ev.vote.remainingSeconds, 1) + "s") : "无"],
        ["已投票", ev.vote && ev.vote.votes ? JSON.stringify(ev.vote.votes) : "—"],
        ["最近结果", ev.last ? (ev.last.result + " (" + (ev.last.reason || "") + ")") : "—"],
        ["累计计数", ev.counts ? JSON.stringify(ev.counts) : "—"],
      ]);

      const sc = data.scale || {};
      setDl("scaleDl", [
        ["启用 / 在线席数", String(sc.enabled) + " / online=" + (sc.online ?? 0)],
        ["HP 系数表", Array.isArray(sc.hp) ? sc.hp.join(", ") : "—"],
        ["伤害系数表", Array.isArray(sc.damage) ? sc.damage.join(", ") : "—"],
        ["当前战斗锁", sc.battle ? ("#" + sc.battle.id + " " + sc.battle.room + "/" + sc.battle.encounter + " online=" + sc.battle.online + " hp=" + sc.battle.hp + "x") : "none"],
        ["统计", "prepared=" + (sc.prepared ?? 0) + " pending=" + (sc.pending ?? 0) + " applied=" + (sc.applied ?? 0) + " inherited=" + (sc.inherited ?? 0)],
        ["错误", sc.error || "none"],
      ]);
      const scRows = Array.isArray(sc.rows) ? sc.rows : [];
      $("scaleRows").hidden = scRows.length === 0;
      $("scaleRows").textContent = scRows.join("\n");

      const ctx = data.seatContext || {};
      setDl("seatCtxDl", [
        ["模式 / 已安装", (ctx.mode || "?") + " / " + String(ctx.installed)],
        ["代表席 / 原生席", (ctx.representative ?? "?") + " (当前 " + (ctx.repSeat ?? "none") + ") / stock=" + (ctx.stockSeat ?? "none")],
        ["帧数", (ctx.frames ?? 0) + " (max " + (ctx.maxFrames ?? 0) + ")"],
        ["计数器", ctx.counts ? JSON.stringify(ctx.counts) : "{}"],
      ]);

      const hub = data.hubLocal || {};
      setDl("hubLocalDl", [
        ["模式 / 地图", (hub.mode || "view") + " / " + (hub.map || "none")],
        ["entries / errors", (hub.entries ?? 0) + " / " + (hub.errors ?? 0) + (hub.lastError ? " (" + hub.lastError + ")" : "")],
        ["decided", (hub.decided ?? 0) + (hub.lastDecided ? " (" + hub.lastDecided + ")" : "")],
        ["parks / unparks", (hub.parks ?? 0) + " / " + (hub.unparks ?? 0)],
      ]);

      const st = data.story || {};
      $("storyPre").textContent = Array.isArray(st.lines) && st.lines.length ? st.lines.join("\n") : "暂无故事状态。";

      const sv = data.h2tSave || {};
      setDl("saveDl", [
        ["保存次数 / 目录", (sv.saves ?? 0) + " / " + (sv.dir || "—")],
        ["最近保存", sv.last ? ("seq=" + sv.last.seq + " bytes=" + sv.last.bytes + " map=" + (sv.last.map || "-") + " world=" + (sv.last.world || "-")) : "无"],
        ["启动恢复", sv.restore ? (sv.restore.result + " from=" + (sv.restore.from || "-") + " seq=" + (sv.restore.seq || "-")) : "—"],
        ["错误", sv.error || "none"],
      ]);

      const cl = data.closure || {};
      $("closurePre").textContent = Array.isArray(cl.lines) && cl.lines.length ? cl.lines.join("\n") : "暂无个人闭包记录。";

      $("rawJson").textContent = JSON.stringify(data, null, 2);
    }

    async function refresh() {
      if (inFlight) return;
      inFlight = true;
      try {
        const res = await fetch("/api/status", { cache: "no-store" });
        if (!res.ok) throw new Error("HTTP " + res.status);
        const data = await res.json();
        render(data);
        $("connState").textContent = "已连接";
        $("connState").className = "badge ok";
        $("errBanner").hidden = true;
      } catch (e) {
        $("connState").textContent = "连接失败";
        $("connState").className = "badge err";
        $("errBanner").hidden = false;
        $("errBanner").textContent = "读取 /api/status 失败：" + (e && e.message ? e.message : String(e));
      } finally {
        inFlight = false;
      }
    }

    async function runCmd(cmd) {
      const text = String(cmd || "").trim();
      if (!text) return;
      $("cmdOutput").textContent = "> " + text + "\n执行中…";
      try {
        const res = await fetch("/api/cmd", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ cmd: text }),
        });
        const payload = await res.json();
        const lines = Array.isArray(payload.lines) ? payload.lines.join("\n") : (payload.error || JSON.stringify(payload));
        $("cmdOutput").textContent = "> " + text + "  [" + (payload.ok ? "OK" : "ERR") + " HTTP " + res.status + "]\n" + lines;
        if (payload.status) render(payload.status);
        else refresh();
      } catch (e) {
        $("cmdOutput").textContent = "> " + text + "\n请求异常：" + (e && e.message ? e.message : String(e));
      }
    }

    async function runSteam(payload) {
      $("steamOut").hidden = false;
      $("steamOut").textContent = "执行中：" + payload.action + "…";
      try {
        const res = await fetch("/api/steam", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(payload),
        });
        const data = await res.json();
        $("steamOut").textContent = "[" + (data.ok ? "OK" : "ERR") + " HTTP " + res.status + "] " + (data.error || JSON.stringify(data.steam || data));
        if (data.status) render(data.status);
        else refresh();
      } catch (e) {
        $("steamOut").textContent = "Steam 请求异常：" + (e && e.message ? e.message : String(e));
      }
    }

    document.querySelectorAll(".cmd-btn").forEach((btn) => {
      btn.addEventListener("click", () => runCmd(btn.dataset.cmd));
    });
    $("steamCreateBtn").addEventListener("click", () => runSteam({ action: "create_lobby", lobbyType: $("steamLobbyType").value }));
    $("steamInviteBtn").addEventListener("click", () => runSteam({ action: "invite" }));
    $("steamLeaveBtn").addEventListener("click", () => runSteam({ action: "leave_lobby" }));
    $("steamRelayBtn").addEventListener("click", () => runSteam({ action: "init_relay" }));
    $("steamJoinBtn").addEventListener("click", () => {
      const lobbyId = $("steamJoinLobbyInput").value.trim();
      if (lobbyId) runSteam({ action: "join_lobby", lobbyId });
    });
    $("exitStartBtn").addEventListener("click", () => runCmd("exit start " + ($("opSeat").value || "1")));
    $("exitConfirmBtn").addEventListener("click", () => runCmd("exit confirm " + ($("opSeat").value || "1")));
    $("exitCancelBtn").addEventListener("click", () => runCmd("exit cancel " + ($("opSeat").value || "1")));
    $("playerAddBtn").addEventListener("click", () => {
      const name = $("playerNameInput").value.trim();
      runCmd(name ? ("player add " + name) : "player add");
    });
    $("cmdForm").addEventListener("submit", (e) => {
      e.preventDefault();
      runCmd($("cmdInput").value);
    });
    $("refreshBtn").addEventListener("click", refresh);
    $("autoPoll").addEventListener("change", () => {
      if (timer) { clearInterval(timer); timer = null; }
      if ($("autoPoll").checked) timer = setInterval(refresh, 1000);
    });

    refresh();
    timer = setInterval(refresh, 1000);
  })();
  </script>
</body>
</html>
]===]

return UI
