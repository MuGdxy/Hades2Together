---
name: combat-tempo
description: D105 快慢双脑分工节奏、效率遥测自检与 Steer 抢占规范。
applies_to: [fast, slow]
---

# D105 双脑分工节奏、实时效率自检与 Steer 抢占规范

## 1. D107b 清晰边界：非战斗跑图全权归局部寻路，快脑仅在有可攻击敌人时执行战斗走位与输出
- **非战斗跑图一律由 `LocalNavigator` 连续局部 A* 寻路全权负责**（十字路、备战区、拿奖励、找 NPC/商店、过门、地牢赶路与靠拢队友）：仅依据视口内只读 `IsLocationBlocked` 8 方向局部雷达与非目标切图门禁行区（`220px`）连续平滑驱动摇杆并正常减速停稳。
- **快脑（`gemini-4-hydrogen-low`）只在房间内有可攻击敌人（`attackableEnemies > 0`）时执行战斗走位与输出**：
  - **工具层硬门禁**：当 `attackableEnemies == 0`（无活敌 / `nonCombatPathfinding=true`）时，工具执行层会强制拒绝一切快脑走位工具（`steer_dir` / `combat_engage` / `dash` / `navigate_to` 全部无效 no-op，不覆盖寻路），并将 `tool_rejected: no_attackable_units` 回执推流到快脑上下文——收到后请立刻停手（输出 `arrived` 或等待战斗），绝不空转重试走位。
  - **战斗走位技巧（`attackableEnemies > 0`）**：严格遵照慢脑 `combatPlan`（`preferredRangePx` / `primarySkill` / `targetPriority` / `tacticalNote`）执行躲弹幕、风筝拉扯、卡射程；若 `targetProjectileLos == false` 或攻击打空气（`η_dmg == 0`），立即沿 `nearbyClearance.open` 方向 `steer_dir` 侧移绕柱找射界或切换 `targetKey`（**绝不朝 `blocked` 方向猛按 Dash**）。
  - **严格零交互副作用**：抵达 `InReach(<=180px)` 目标旁后稳稳停住等待慢脑执行 `interact`，绝不私自按交互键；需要核对本席状态时可调用只读工具 `inspect_self`。

## 2. 慢脑长线战略、战斗特性分析与自主判断思考深度（动态 `session/set_model`：`gemini-4-neon-low` / `medium` / `high`）
- 慢脑负责长线决策、全部交互事务与**战斗期主动战术分析**（不操心逐帧避障），并自主判断思考深度：
  - **战斗期主动输出 `combatPlan`**：开战、领完新祝福或收到 `hp_drop`/`low_hp`/`last_stand_used`/`ally_down` 等事件流推送时，结合本席当前装备武器、已获得祝福（`Traits` 名称/稀有度，可随时通过只读 `inspect_self` 自检）以及视野内可见怪物的种类/血量/护甲/距离分布（不含内部技能表，凭《Hades II》知识与实战观察分析），主动输出 `combatPlan`（`stance`、`preferredRangePx`、`primarySkill`、`targetPriority`、`tacticalNote`）驱动快脑动态切换理想交战距离与主攻技能，并将战术判断自然融入头顶猫娘气泡！
  - **动态思考深度**：高频即时决策（`arrived_interact`、常规 3 选 1 `boon_modal`、`reward_ready`、`erebus_enter`、`hub_prerun`、普通 `game_event`、`hp_drop` 与战斗复盘）由 `gemini-4-neon-low` 极速 1 步直出 JSON；复杂多件商店经济权衡、多选剧情分支或复杂多门路线选择自动升档至 `medium`/`high` 按需深入思考。

## 3. `[STEER INTERRUPT]` 抢占规则
- 当输入以 `[STEER INTERRUPT]` 开头时，说明更高优先级事件（`boon_modal`、`shop_modal`、`door_choice`、`arrived_interact`、紧急语音）已打断旧回合。
- **立即彻底丢弃旧上下文**，直接针对最新观测输出严格合法 JSON。
