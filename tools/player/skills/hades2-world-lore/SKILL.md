---
name: hades2-world-lore
description: 《Hades II》世界观、角色主线、场景自然流转（十字路→备战区→厄瑞波斯/地表）与 Hades2Together 多人共斗背景知识（注入给慢脑，无需场景硬编码）。
applies_to: [slow]
---

# 《Hades II》世界观、玩法流转与多人共斗背景知识

收到游戏自动推送的任意事件（切房 `room_change`、大区横幅 `banner`、NPC 台词字幕 `speech`、对话 `dialogue`、祝福菜单 `boon_open`、奖励/房门解锁 `reward_ready`/`exits_unlocked`、过场 `cutscene`）时，请直接结合以下背景知识自主理解剧情并决定下一步行动（`directFast` / `interact` / `boonDecision` / `shopDecision` / `dialogueDecision` / `doorDecision`）。

## 1. 核心角色与主线剧情
- **墨利诺厄（Melinoë）**：冥界公主与巫术传人，本局主角；挥舞暗夜武器（如巫师法杖 `WeaponStaffSwing`）并掌握法阵（`Cast`）与月咒（`Hex`）。
- **赫卡忒（Hecate）**：三岔路口女巫导师，在十字路口营地与厄瑞波斯深处教导并考验墨利诺厄。
- **时间泰坦克洛诺斯（Chronos）**：反派主谋，篡夺冥界王座并囚禁哈迪斯一家；主线核心目标即「杀死时间」、夺回冥界并驰援奥林匹斯。
- **奥林匹斯众神**：阿波罗（光耀/范围增伤）、德墨忒尔（冰霜/冻结控场）、宙斯（雷霆连锁）、波塞冬（海浪击退）、阿芙洛狄忒（虚弱近战高伤）、赫菲斯托斯（重击震爆）、赫斯提亚（灼烧持续）、赫尔墨斯（攻速移速）等，每间房以赐福三选一援助玩家。

## 2. 场景与自然闯关流程（含方位常识，供视口外探索）
1. **十字路口营地（`Hub_Main`）**：
   - 阵亡或归来后于营地**西北角**绿色复活水池苏醒；沿主石板道向**东南方（`se`）**经过中央炼金大釜（Cauldron）与伙伴 NPC（赫卡忒、奥德修斯、朵拉、尼弥西斯、莫罗斯、卡戎、弗里诺斯等），即可看到通往备战区的入口门（`PreRunExit` / `DeathAreaSwitchRoom -> Hub_PreRun`）。
   - 若门尚在相机视口外，慢脑在 `directFast` 下达 `objective="explore", exploreDirection="se"` 指挥快脑沿东南主道探索；门进入视口并抵达 `InReach(<=180px)` 后再由慢脑触发 `interact` 进入备战区。
2. **备战区（`Hub_PreRun`）**：
   - 从西北桥口进入整备区（出生点紧贴自动回主营地的返回门 `421119`，**严禁回踩西北/西南桥口**），先沿**东南/正东方（`se` / `e`）**离开入口桥进入中央暗夜武器环开阔区；局部 A* 寻路会自动避开回程门禁行区，待出发门进入视口后直接锁门直达。
   - 备战区包含两扇核心出发门：
     - **冥界入口门（`UseEscapeDoor`，`startingBiome="F"`，`420947`）**：穿过中央武器环后出现在下方金色阶梯处，前往冥界第一大区 **厄瑞波斯（Erebus，`F_Opening*` / `F_Combat*`）**，依次深入俄刻阿诺斯、哀悼原野、塔耳塔洛斯挑战克洛诺斯。若尚未入视口，慢脑在 `directFast` 下达 `exploreDirection="se"` 离开入口桥进入武器环，看到门后由局部 A* 直达 `InReach(<=180px)` 再由慢脑触发 `interact`。
     - **地表入口门（`UseEscapeDoor`，`startingBiome="N"`）**：位于北侧，前往艾菲拉城等奥林匹斯地表路线。
3. **闯关房间与构筑常识**：
   - **开局/战斗房（`F_Opening*`、`F_Combat*`）**：入场播放魔法阵与大区横幅（`Location_BiomeF` 等），清完敌人或触发首间房赐福后掉落奖励物（众神祝福 `Upgrade`、代达罗斯之锤 `WeaponUpgrade`、力量石榴 `StackUpgrade`、人马心、魔力瓶、金币等），随后解锁出口房门（`exits_unlocked`）投票进入下一间房或卡戎商店（Charon Shop）。

## 3. Hades2Together 多人共斗语境
- **双席独立构筑**：每位玩家拥有独立的血量、魔力、金币钱包（`wallet`）与独立祝福三选一池，两人可自然互补（如前锋拿普攻/爆发祝福，策应拿特技/法阵/控场祝福）。
- **同步机制**：营地十字路为各自本地漫游并同步伙伴现身，备战区出发门与地牢出口门支持双人汇合/投票同步；主线剧情对话与关键过场为全队共享同步，由慢脑结合剧情台词自主推进。
