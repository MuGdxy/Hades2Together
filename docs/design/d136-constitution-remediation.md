# D136 — 双接口宪章、状态-视觉单向分离、显式兜底与零魔法数整改任务单

> **依据**：[`docs/architecture-target.md`](../architecture-target.md) §1–§5（计算图架构 + D122 零 Hack + D136 双接口与单向投影公理）与 [`CONTRIBUTING.md`](../../CONTRIBUTING.md)（D122 / D124 / D126）。
> **审查原则**：**默认否决、自证方准、杜绝任何以“实现复杂”为由的妥协**。Implementer 必须逐项根治；随后由只读审阅者（Claude Code Opus 5.5）按本单逐条严格验收，任何一项不达标即整体打回。

---

## 一、必须遵守的三条宪章红线

1. **有且仅有两套合法可用接口**：
   - **接口一（原生引擎接口，经多人适配）**：战斗、换房、NPC 交互、对话、祝福、演出等与原版逻辑完全一致的部分必须运行原版引擎逻辑；禁止手抄/裁剪山寨版原版流程。
   - **接口二（显式中心化 Multiplayer API）**：凡因多人额外新增的机制（过门/出生散射、联机屏障、投票、跨图合流/租约、未来交易等），全部收口至显式中心化 Multiplayer API 模块并严格限定可操作范围。
2. **状态与视觉严格单向分离（观察者不变性）**：
   - 所有视觉与衍生行为（动画、淡入淡出、特效、UI 等）都只是**检查 `State` 后生效的纯附属品**（`Visual = f(State)`）。
   - 禁止反向因果边：视觉/动画绝不得改写内生状态、绝不得阻塞或延迟状态迁移、绝不得用 `FadeIn`/`FadeOut`/`wait` 掩盖状态转换；无论 GUI、CLI 还是无头模式，内生逻辑与接口完全一致。
3. **显式兜底 + 零魔法数（D126）**：
   - 所有兜底路径必须显式命名、计数、记录原因并暴露到状态/日志，严禁静默回退。
   - 所有可调数值参数（算法、控制回路、网络滤波/缓冲、探针、超时宽限）必须声明在 `src/config.lua` `Config.SCHEMA`（含 `default / min / max / unit / group / meaning`）并同步 `docs/design/parameters.md`，通过 `tests/canonical_basis.lua` 零漂移校验。

---

## 二、逐项整改清单

### A. 回归原生引擎接口（杜绝自创替代机制）

| 编号 | 文件与行号 | 现状违规 | 整改目标 |
|---|---|---|---|
| **A1** | `src/hack/guest_gate.lua:380-487` (`Gate.startRoom`) | 手抄裁剪原版 `RoomLogic.lua:StartRoom`，自创 `camera()` 与 `FadeOut(0)/FadeIn(0)` 夹心 | 消除山寨拼接与视觉夹心：在 `GuestGate` 沙箱边界下保持与原版 `StartRoom` 对齐的确定性流程，明确分离「房间状态加载」与「视觉淡入/入场演出」，零猜测、零多余 `FadeOut(0)/FadeIn(0)` |
| **A2** | `src/client/talk_local.lua:151-185` (`TalkLocal.closeScreen`) | 手抄原版 `CloseDialogScreen` 字段清单，并挂 `g.wait(0.3)` 异步协程延迟销毁 UI 同时提前解输入锁 | 中断/关闭对话优先复用原版关闭接口，中断清理态**同步原子关闭（0 延迟）**，彻底消除 0.3s 悬空协程与手抄字段漂移 |
| **A3** | `src/hack/hub_mode.lua:749-764` | 备战区集结切图篡改原版 `DeathAreaSwitchRoom` 参数（`swArgs.HeroStartPoint = swArgs.HeroEndPoint`）并批量 `UseableOff` 所有 `AutoActivate` 门 | 原样调用原版 `DeathAreaSwitchRoom(door, door.OnUsedFunctionArgs)`；将 `AutoActivate` 切图门触发圆盘纳入中心化多人散射可行域约束（见 **B2**） |
| **A4** | `src/client/boon_menu.lua:303-365`, `src/client/dialogue_view.lua:541-632` | 生产代码内嵌自创山寨 Mock UI（`openMockFallback` / `runMockFallback`） | 生产代码只走原版 `OpenUpgradeChoiceMenu` / `DisplayTextLine`；Mock 实现移出生产逻辑（仅保留于 `tests/` 测试桩），生产缺失原版入口时走显式错误/兜底登记 |

---

### B. 显式中心化 Multiplayer API（多人新增机制统一收口）

| 编号 | 文件与范围 | 现状违规 | 整改目标 |
|---|---|---|---|
| **B1** | 新建/整理中心化 Multiplayer API 门面（如 `src/multiplayer/api.lua` 或 `src/gameplay/mp_api.lua`） | 多人新增能力（散射落位、屏障就绪、投票、合流、显式兜底登记）分散在各模块内部，无统一显式声明边界 | 建立**显式中心化 Multiplayer API**，以清晰白名单/契约暴露所有多人额外操作（`scatter` / `roomBarrier` / `cutsceneBarrier` / `exitVote` / `hubMerge` / `fallbacks` 等），业务侧仅通过此中心化 API 或多人适配后的原生引擎接口交互 |
| **B2** | `src/hack/seat_nav.lua:374-430` (`makeBlockedProbe`) | 多人散射可行域未排除 `AutoActivate` 切图门触发区，导致 `hub_mode.lua` 被迫篡改 `HeroStartPoint` | 在 `SeatNav` 可行域探针中将房间内活跃 `AutoActivate` `DeathAreaSwitchRoom` 门的触发圆盘（半径取门属性 + `Config.SCHEMA.seatNavAutoDoorClearance`）显式建模为排斥区，彻底根治 `Hub_PreRun` 返回门误触 |
| **B3** | 全局显式兜底登记原语（由中心化 Multiplayer API 提供） | 兜底分散且静默（见 **F1–F7**） | 提供统一 `Fallback.record(bucket, name, detail, logFn)` 原语：任何不可避免的兜底必须显式命名、计数、记录原因与告警，并可在状态/测试中直接断言 |

---

### C. 状态与视觉严格单向分离（消除反向因果边与动画遮丑）

| 编号 | 文件与行号 | 现状违规（视觉反写/阻塞 State） | 整改目标 |
|---|---|---|---|
| **S1** | `src/client/cutscene_play.lua:294,310,419,531,572,603,626,650` | 7 种过场各自手写 `cleanup`，用 `FadeIn(0.25/0.3/0.35)`、`AdjustColorGrading(0.2~0.35)`、硬编码 `540` 速度掩盖状态切换并反向操控输入锁与英雄属性 | 状态机转换与视觉清理严格解耦：抽为单一原子视觉复位原语（`Duration = 0`，不以渐变掩盖状态切换），移除硬编码 `540`（读原版 `GetUnitDataValue` / `HeroData.Speed`，缺失则显式登记不写回），避免 7 份手工 cleanup 漂移 |
| **S2** | `src/hack/guest_gate.lua:441-443` & `:328` | `GuestStartRoom` 状态初始化里夹入 `FadeOut(Black, 0)` -> `FadeIn(0)` | 从房间状态初始化中移除人为 `FadeOut(Black, 0)` 夹心；画面清黑仅由视觉投影层响应状态执行 |
| **S3** | `src/client/hub_local.lua:695-700` | 退出十字路口本地模式时使用 `FadeIn({ Duration = 0.1 })` 渐入掩盖状态切换 | 切模式瞬间原子复位视觉态（`Duration = 0`），不以 0.1s 渐入遮盖状态变更 |
| **S4** | `src/client/talk_local.lua:151-176` | 对话状态已结束并解锁输入，却留 `g.wait(0.3)` 协程延迟销毁 `ActiveScreens.Dialog` | 彻底消除 0.3s 异步悬空协程：状态结束即同步原子闭合 UI 与屏幕态 |
| **S5** | `src/client/room_intro.lua:303-315` | 视觉入场演出临时改写 `CurrentRun.IsDreamRun` 并在缺失函数时回退 `FadeIn(0.1)` | 视觉层禁止写回全局状态（仅用只读代理 `runProxy`）；缺失原版入口时走显式兜底登记且 `Duration = 0` 原子复位 |
| **S6** | `src/hack/authlean.lua:118-126` & `src/gameplay/presentation_effects.lua:83-97` | 无头服务端用固定 `g.wait(0.05)` 模拟 `FullScreenFadeOutAnimation` 视觉过渡，用 `1.0s` 硬超时模拟 `WaitForEndOverlookAdvancedInput` | 审查并自证闭源必要性：若无头服务端不依赖 0.05s 视觉缓冲即可推进状态则归零（彻底切断视觉对状态推进的阻塞）；任何确需保留的超时保护必须入 `Config.SCHEMA` 并显式注明闭源必要性 |
| **S7** | `src/client/hub_local.lua:815-831` | 队友动作表现硬编码 `STOP_GRACE = 0.15`、`ACT_CLIP_TIMEOUT = 0.35`、`INTERP_RATE = 18.0` | 纯视觉衍生参数全部纳入 `Config.SCHEMA` 且确保仅单向读状态生效，绝不反写任何权威/本地玩法状态 |

---

### D. 显式兜底清单（消除所有静默回退）

| 编号 | 文件与行号 | 当前静默回退 | 整改目标 |
|---|---|---|---|
| **F1** | `src/client/cutscene_play.lua:535-541` | `readInitialSpeed` 静默 `return 540` | 读 `GetUnitDataValue` -> `HeroData.Speed`；均缺失时显式 `Fallback.record(..., "hero_speed_missing")` 并跳过覆盖 |
| **F2** | `src/client/cutscene_play.lua:185-195` | `resolveInterstitial` 缺 `cue.tbl` 静默回退 `RunIntroData` 首项 | 显式 `Fallback.record` 或显式报错拒绝 |
| **F3** | `src/client/view.lua:828-840` & `src/hack/guest_gate.lua:319-325` | 切房入口坐标在 `own_hero` / `authority_stock_hero` / `room.HeroStartPoint` 之间静默回退 | 显式记录 `spawnSource` 字段与 `Fallback.record` 计数，并在状态面板可见 |
| **F4** | `src/client/own_seat.lua:676-692` | `localPad -> Move() -> Teleport` 三层暂停驱动静默降级 | 显式记录 `own.pauseDriveMode` 与 `Fallback.record` 计数 |
| **F5** | `src/client/boon_menu.lua:303-365` & `src/client/dialogue_view.lua:541-632` | 缺原版 UI 函数时静默落入 Mock UI | 移出生产 Mock UI（见 **A4**），生产缺原版入口显式报错并记录 |
| **F6** | `src/client/net_hud.lua:49-52` | `g.ScreenWidth` 缺失时静默 `or 1920` | 显式 `Fallback.record` 或纳入配置默认宽 |
| **F7** | `src/hack/cutscene.lua:448,561`, `src/hack/dialogue.lua:442`, `src/hack/room_sync_hook.lua:123` | 无 `waitUntil` 时静默回退 `g.wait(...)` 轮询 | 显式记录 `waitMode = "event" | "poll_fallback"` 与 `Fallback.record` 计数（仅测试桩触发，实机若触发必告警） |

---

### E. 零魔法数清单（D126 全量收口至 `Config.SCHEMA` + `docs/design/parameters.md`）

| 编号 | 文件与行号 | 待收口魔法数 | 归属 Schema Group |
|---|---|---|---|
| **M1** | `src/client/view.lua:253-266` | `1.0`（时钟跳变重置阈值）、`0.25`（单样本抖动上限）、`0.0625`（RFC-3550 EWMA 1/16）、`0.2`（rate 最小观测窗） | Group 6 `net_sync` |
| **M2** | `src/client/view.lua:337-364` | `0.5`（初始抖动系数）、`1.15`（最小缓冲周期）、`4.0`（最大缓冲周期）、`3.0`（抖动增益）、`0.02`（缩窗斜率）、`0.25`（starved 增量） | Group 6 `net_sync` |
| **M3** | `src/client/view.lua:46-50` | `TELEPORT_JUMP_DIST = 350`、`TELEPORT_MAX_SPEED = 2200`、`FALLBACK_MOVE_RECOVER = 0.35`、`DELAY_PERIODS = 2`、`OFFSET_WINDOW = 20` | Group 6 `net_sync` |
| **M4** | `src/client/connection.lua:206,557-567` | `0.25`（RTT EWMA 权重）、`0.5`（首个 ping 延迟）、`1.0`（ping 间隔）、`16`（ping seq 保留窗） | Group 6 `net_sync` |
| **M5** | `src/client/own_seat.lua:53-66` | `HIT_HOLD = 0.5`、`PAUSE_MIN_STICK = 0.32`、`PAUSE_LEAD_GAIN = 0.65`、`PAUSE_MOVE_SUCCESS = 6`、`STEADY = 1.0` | Group 3 `own_seat` |
| **M6** | `src/client/net_hud.lua:11,77,108-111` | `REFRESH_SECONDS = 0.5`、`dt >= 0.25`、`rttWarnMs = 50`、`rttBadMs = 120` | Group 6 `net_sync` |
| **M7** | `src/authority/server.lua:23-30,649` | `HANDSHAKE_SECONDS = 2`、`MAX_WATCHERS = 4`、`INPUT_MAP_LIMIT = 256`、`ACCEPTS_PER_POLL = 16`、`stepDtMin = 0.01`、`stepDtMax = 0.25`、`stepDtDefault = 0.05` | Group 4 `authority_obs` / Group 6 `net_sync` |
| **M8** | `src/client/agent_bridge.lua:41` | `EXTERNAL_IDLE_GRACE_SEC = 8.0` | Group 5 `agent_bridge` |
| **M9** | `src/hack/seat_nav.lua` (新增 **B2**) | `seatNavAutoDoorClearance`（`AutoActivate` 切图门排斥安全余量，px） | Group 2 `seat_nav` |
| **M10** | `src/client/hub_local.lua:815-830` | `STOP_GRACE = 0.15`、`INTERP_RATE = 18.0`、`ACT_CLIP_TIMEOUT = 0.35` | Group 6 `net_sync` |
| **M11** | `src/authority/hub_stream.lua:433` | `local stepDt = dt or 0.05` | 强制传参或走 Schema + 显式兜底登记 |

---

## 三、验收硬门禁

1. **全量离线测试零失败**：`python tests/all.py --tier offline`（包含全部 Lua + Python 测试，特别是 `tests/canonical_basis.lua` 强制验证 `src/config.lua` `Config.SCHEMA` ↔ `docs/design/parameters.md` 100% 零漂移）。
2. **新增针对性单测**：
   - 中心化 Multiplayer API 边界与显式兜底登记计数测试；
   - `SeatNav` 对 `AutoActivate` 切图门触发圆盘的排斥约束测试 + `hub_mode.lua` 原样调用 `DeathAreaSwitchRoom` 测试；
   - 状态-视觉单向分离测试（验证关闭/跳过视觉后状态转移序列完全一致，零悬空 0.3s 协程、零 `FadeIn` 阻塞状态）。
3. **绝对红线**：
   - 严禁修改真实 `C:\Users\81946\Saved Games\Hades II\Profile1.sav`（SHA-256 前 12 位必须保持 `EE30588FF43F`）；
   - 严禁新增 `.ps1` 文件（`git ls-files "*.ps1"` == 0）；
   - 严禁在 `Hades2.exe` 运行时覆写 `runtime\instances\*` 插件目录。
4. **独立严格审阅（Claude Code Opus 5.5 只读审阅）**：
   - Implementer 完成后，由 Claude Code Opus 5.5（只读，绝不改代码、绝不接受“实现复杂”妥协）对照本文 `A1–A4 / B1–B3 / S1–S7 / F1–F7 / M1–M11` 与 `docs/architecture-target.md` §1–§5 逐条审查；任何未达标项一律打回重做。
