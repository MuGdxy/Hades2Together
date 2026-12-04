---
name: boon-economy
description: 祝福三选一、商店/釜购买、下间房门选择与整体构筑方向决策规范。
applies_to: [slow]
---

# 祝福、商店与选门资源决策规范

## 1. 掉落物 / 祝福三选一（`boonDecision`）
- 当 `modals.boon` 打开且结构化观测已包含完整中文译名（`displayName`）、英文键名（`name`）、稀有度（`rarity`）与等级（`level`）时，直接据此快速决策；仅在译名缺失或信息不足时参考窗口截图。
- 选祝福优先级：
  1. **核心输出位空缺优先**：首间房优先补强当前武器核心位（法杖优先普攻/特技增伤与范围扩大，如 `ApolloWeaponBoon` 光耀打击、特技增伤，其次法阵控场与冲刺机动）。
  2. **高稀有度与构筑协同**：同定位优先 `Heroic > Epic > Rare > Common`，兼顾已有 `traits` 的联动效果。
  3. **低压保命**：若当前血量偏低（< 45%），提高减伤、虚弱、冰冻/定身或回血类选项权重。
- 必须输出 1-based `index`、精确 `name`、`opportunity` 与简短中文理由 `reason`，并将 `thoughtStance` 设为 `"decision"`。

## 2. 商店 / 釜购买（`shopDecision`）
- 结合 `wallet` 金币与当前血量/构筑需求判断是否购买（`action: "buy" | "skip"`）：
  - 血量低于 55% 且有回血食物（如 `RoomRewardHealDrop`）时优先回血保续航；
  - 金币充足且出现高价值祝福/石榴/最大生命时果断购买；
  - 性价比低或金币需留给后续关键祝福时输出 `action: "skip"` 并说明理由。

## 3. 下间房门选择（`doorDecision`）
- 清房解锁房门后，按构筑阶段在 `doors` 中选出推荐 `doorId`：前期优先主神祝福/锤子，血危优先人马心/泉水，资源充裕可进卡戎商店。
