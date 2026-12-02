# 权威进程内置服务器运维网页（D055）

依据用户决定 **D055**（取代独立 PowerShell 进程控制页，属发行包 `src/`）：权威模组（`role == "serve"`）在游戏进程内通过 Hell2Modding 内置的 `luasocket` 提供一个小型非阻塞 HTTP 状态与运维服务，随权威启动和退出，状态直接读取权威内存，指令通过与 CLI 相同的函数分发（D037）。

## 1. 模块与生命周期

- **服务端实现**：[web.lua](../src/authority/web.lua)（非阻塞 HTTP 状态机、RFC 8259 JSON 编解码、内存状态采集、路由与安全校验）与 [web_ui.lua](../src/authority/web_ui.lua)（零外部 CDN 依赖的中文单页运维面板）。
- **配置项**（[config.lua](../src/config.lua)，支持 [main.lua](../src/main.lua) 热更新重读）：
  - `webEnabled = true`：仅 `role == "serve"` 时启用；`play` 访客端绝不监听任何 HTTP 端口。
  - `webBind = "127.0.0.1"`：默认仅绑定本机回环；需要局域网运维时可手动修改为局域网地址。
  - `webPort = 27781`：默认端口避开 `port=27778`、`devPort=27779`、`playerPort=27780`。设为 `false` 可禁用；端口被占用时安全降级为 `state=error` 并记日志，绝不导致游戏崩溃。
  - **trio 测试环境端口**：trio 第 1 套的 `latency-guest1` 中转占用了 `27781`（`PlayerPort + 1`），因此 [plugin.ps1](../tools/dual/plugin.ps1) 为 trio `server` 覆写 `config.webPort = PlayerPort + 3`（第 1 套 `27783`、第 2 套 `27793`，依此类推），互不冲突且支持多套并行。
- **非阻塞主循环**：`Web:step(now)` 在 [reload.lua](../src/reload.lua) 的 `frame()` 中每帧调用，所有 socket 设为 `settimeout(0)`，受单帧时间预算（`4 ms`）、单帧最多 accept 数量（`8`）、最大并发客户端（`16`）与慢连接超时（`5 s`）保护，绝不阻塞游戏主循环。
- **热更新（D051）**：`Web.STATE_SCHEMA = 1`；热更新时若监听地址与端口未变则通过 `rebind` / `Web.adopt` 原地换类保留活连接；若 `webEnabled` 改为 `false` 或 `webBind`/`webPort` 变更，则先关闭旧监听释放端口后再按新配置重绑，不泄漏 socket 也不触发 `EADDRINUSE`。
- **可观测性**：权威 `status.txt`（[menu.lua](../src/hack/menu.lua)）输出一行：
  `authWeb state=listening|disabled|error bind=<ip> port=<port|none> requests=<n> errors=<n>`

## 2. HTTP 接口与安全边界

| 路径 | 方法 | 说明 |
| --- | --- | --- |
| `/` 或 `/index.html` | `GET` | 自包含中文运维网页（自动每秒轮询 `/api/status`，提供常用运维按钮与指令输入框） |
| `/api/status` | `GET` | 直接从权威内存采集并返回结构化 JSON：角色与在线席位（名册、D080 在线状态与心跳间隔、网络 ack/seq、角色 HP/位置/输入状态）、当前房间与夜阶段、`roomSync` 进房屏障、`exitVote` 跨图投票（含 `exitVoteSeconds` 配置值）、`seatContext` 席位上下文计数、`scale` 难度缩放、`hubLocal` 十字路口本地模式、`story` 故事状态、`h2tSave` 自动保存与 `closure` 个人闭包、`build`/热更信息、`authWeb` 状态与核心配置 |
| `/api/cmd` | `POST` | 请求体 `{"cmd": "..."}`；调用 `Menu.execute` → `Console.execute` + `Menu.handlers`（与 CLI 队列完全同一分发函数，D037），返回 `{ok, lines, status}` |

### 安全与鲁棒性

- **防 CSRF**：`POST /api/cmd` 要求 `Content-Type: application/json`，且校验 `Sec-Fetch-Site != cross-site` 与同源 `Origin`（若请求携带 `Origin`，必须与 `Host` 或监听 `bind:port` 一致，否则返回 `403`）。
- **发行命令白名单（D029）**：`/api/cmd` 仅允许发行合法运维命令（`help`、`status`、`players`、`player list|add|remove`、`config [key]`、`scale`、`exit`、`h2tsave`、`seatctx`、`aggro`、`reward`、`boon`、`talk`、`use`、`wallet`（只读）、`buy`、`gift`、`questlog`、`story status`、`clone`）；显式拦截 `Console.extensions` 测试包命令（如 `enter`、`env`、`wallet set`、`story initiator` 等）与 `input`，即使在带 `testPackage` 的测试环境也返回 `403`。
- **字节上限与异常隔离**：单请求上限 `16 KB`（头 `8 KB`、体 `8 KB`），超限返回 `413`（带半关闭 linger 避免 Windows TCP RST 冲掉响应）；畸形 HTTP / 非法 JSON 返回 `400`；未知路径 `404`；不允许的方法 `405`；慢连接超时断开并计数 `errors`，服务持续健康。

## 3. 测试与实机验证

- 离线测试：[tests/auth_web.lua](../tests/auth_web.lua)（接入 [tests/all.py](../tests/all.py)），使用真实回环 LuaSocket 覆盖 HTML、JSON 读回、`/api/cmd` 与 CLI 一致性、D029 拦截、CSRF/Content-Type/400/404/405/413/慢客户端超时、`play` 不监听、端口占用降级、`reload.lua` 热更新换端口释放旧端口与关闭。
- 实机验证：[tools/trio/live-authweb.ps1](../tools/trio/live-authweb.ps1)，经 `trio run --owner authweb` 在三实例上核对真实 HTTP `/`、`/api/status`、`/api/cmd`、访客零监听与木偶呈现、`Saved Games` 不变，并录制视频 `authweb/live`。
