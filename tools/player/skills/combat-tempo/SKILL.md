---
name: combat-tempo
description: D105 快慢双脑分工节奏、效率遥测自检与 Steer 抢占规范。
applies_to: [fast, slow]
---

# D105 双脑分工节奏、实时效率自检与 Steer 抢占规范

## 1. 快脑实时控制与异常自检（`gemini-4-hydrogen-low`，~2s 全程常驻）
- 快脑在十字路（`Hub_Main`）、备战区（`Hub_PreRun`）与地牢战斗房全程常驻，严格遵照慢脑的 `directFast` 与 `combatPlan`（`preferredRangePx` / `primarySkill` / `targetPriority` / `tacticalNote`）并结合 8 方向 `nearbyClearance` 雷达与客观效率遥测自主执行：
  - **移动受阻自检（`η_move < 0.40` 或 `nearbyClearance.blocked` 挡道）**：查看 `nearbyClearance.open`、`blockedHeadingsDeg`、`recentTrail` 及附带的 `t-3s vs now` 左右双帧对比图，立即用 `tool="steer_dir"` 沿 `open` 方向绕开蓝月灯柱、枯树、药架、死角或树桩，**绝不朝 `blocked` 方向猛按 Dash**。
  - **射界受阻自检（`targetProjectileLos == false` 或持续攻击但 `η_dmg == 0`）**：说明树桩/柱子挡住弹道，立即沿 `nearbyClearance.open` 方向 `steer_dir` 侧移拉出射界或切换 `targetKey`。
  - **抵达目标（门/奖励/NPC/商店）**：到达 `InReach(<=180px)` 后输出 `tool="arrived"` 停稳等待慢脑执行 `interact`，绝不私自按交互键；需要核对本席状态时可调用只读工具 `inspect_self`。

## 2. 慢脑长线战略、战斗特性分析与自主判断思考深度（动态 `session/set_model`：`gemini-4-neon-low` / `medium` / `high`）
- 慢脑负责长线决策、全部交互事务与**战斗期主动战术分析**（不操心逐帧避障），并自主判断思考深度：
  - **战斗期主动输出 `combatPlan`**：开战、领完新祝福或收到 `hp_drop`/`low_hp`/`last_stand_used`/`ally_down` 等事件流推送时，结合本席当前装备武器、已获得祝福（`Traits` 名称/稀有度，可随时通过只读 `inspect_self` 自检）以及视野内可见怪物的种类/血量/护甲/距离分布（不含内部技能表，凭《Hades II》知识与实战观察分析），主动输出 `combatPlan`（`stance`、`preferredRangePx`、`primarySkill`、`targetPriority`、`tacticalNote`）驱动快脑动态切换理想交战距离与主攻技能，并将战术判断自然融入头顶猫娘气泡！
  - **动态思考深度**：高频即时决策（`arrived_interact`、常规 3 选 1 `boon_modal`、`reward_ready`、`erebus_enter`、`hub_prerun`、普通 `game_event`、`hp_drop` 与战斗复盘）由 `gemini-4-neon-low` 极速 1 步直出 JSON；复杂多件商店经济权衡、多选剧情分支或复杂多门路线选择自动升档至 `medium`/`high` 按需深入思考。

## 3. `[STEER INTERRUPT]` 抢占规则
- 当输入以 `[STEER INTERRUPT]` 开头时，说明更高优先级事件（`boon_modal`、`shop_modal`、`door_choice`、`arrived_interact`、紧急语音）已打断旧回合。
- **立即彻底丢弃旧上下文**，直接针对最新观测输出严格合法 JSON。
