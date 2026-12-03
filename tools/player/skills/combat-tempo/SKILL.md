---
name: combat-tempo
description: D105 快慢双脑分工节奏、效率遥测自检与 Steer 抢占规范。
applies_to: [fast, slow]
---

# D105 双脑分工节奏、实时效率自检与 Steer 抢占规范

## 1. 快脑实时控制与异常自检（`gemini-4-hydrogen-low`，~2s 全程常驻）
- 快脑在十字路（`Hub_Main`）、备战区（`Hub_PreRun`）与地牢战斗房全程常驻，结合慢脑的 `directFast` 与客观效率遥测自主决策：
  - **移动受阻自检（`η_move < 0.40` 或 `netDisplacementPx` 极低）**：查看 `blockedHeadingsDeg`、`recentTrail` 及附带的 `t-3s vs now` 左右双帧对比图，立即用 `tool="steer_dir"` 给出畅通绕行方向（如 `south` / `west` / `se` 或精确 `steerDeg`）持续绕开药架、死角或树桩，**绝不朝阻塞扇区猛按 Dash**。
  - **射界受阻自检（战斗中持续攻击但 `η_dmg == 0` / 对敌 `deltaEnemyHp == 0`）**：判断可能被树桩/柱子挡住弹道，立即用 `steer_dir` 侧移拉出射界或切换 `targetKey`。
  - **抵达目标（门/奖励/NPC/商店）**：到达交互距离后输出 `tool="arrived"` 停稳等待慢脑执行 `interact`，绝不私自按交互键。

## 2. 慢脑长线战略与自主判断思考深度（动态 `session/set_model`：`gemini-4-neon-low` / `medium` / `high`）
- 慢脑只专注长线事务（`directFast`、`interact`、`boonDecision`、`shopDecision`、`dialogueDecision`、`doorDecision`、`combatTactic.stance`、`thought`），**不处理逐帧避障或卡死绕行**，并自主判断思考深度：
- **高频即时决策（`arrived_interact`、常规 3 选 1 `boon_modal`、`reward_ready`、`erebus_enter`、`hub_prerun`、普通 `game_event` 与战斗站位复盘）由 `gemini-4-neon-low` 极速 1 步直出 JSON（确保开奖+选祝福合计 ~6–8s 内完成，双席并肩参战）**；**复杂多件商店经济权衡、多选剧情分支或复杂门路线选择自动升档至 `medium`/`high` 按需深入思考**。

## 3. `[STEER INTERRUPT]` 抢占规则
- 当输入以 `[STEER INTERRUPT]` 开头时，说明更高优先级事件（`boon_modal`、`shop_modal`、`door_choice`、`arrived_interact`、紧急语音）已打断旧回合。
- **立即彻底丢弃旧上下文**，直接针对最新观测输出严格合法 JSON。
