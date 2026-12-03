# Hades2Together M0 里程碑全流程三端实机总验收报告（D059）

- **主干分支**：`h2t-development`（基线合入提交 `7fdcad1`，合并 `h2t-mrun-b` `2baced4` 与 `h2t-mrun-a` `7fdcad1`）
- **验收日期**：2026-12-02 ～ 2026-12-03
- **覆盖范围**：从新存档开场（S0）→ 十字路口（S1）→ 冥界一夜（S2）→ 地表开门（S3）→ 莫洛斯与解咒（S4）→ 地表一夜（S5）→ 扎格列欧斯链与长矛（S6）→ 止风（S7）→ 止时（S8）→ 终局决战与回忆（S9）→ 完整片尾滚动（S10）→ 命运三女神尾声（S11），外加 T10 多人专属边（X1–X5）。
- **核心结论**：**12 / 12 分区 + 5 / 5 多人专属边、总计 105 / 105 项三端实机跳转验证 100% 通过**；已发布 **13 支中文 OBS 三窗（权威 + 席 1 + 席 2）实机验收录像**；所有实机轮次 `viewGuard +0/+0`、`gatePersist +0/+0`、`userObsFilesUnchanged = true`，且真实玩家存档目录 `C:\Users\81946\Saved Games\Hades II`（13 个文件）哈希前后对比全部 `equal = true`。
- **分片细表**：
  - 前半程明细（S0–S5 & X1–X5，63/63 PASS）：`docs/research/milestone-m0-s0s5.md`
  - 后半程明细（S6–S11，42/42 PASS）：`docs/research/milestone-m0-s6s11.md`
  - 跳转规范基线：`docs/research/milestone-transitions.md`、`docs/milestone.md`

---

## 1. 全 12 段 + 多人边验收与中文录像总表（105 / 105 PASS）

视频展示页：`/site/Es3xLA5-iG7B/jnocuSjdodw8im0Rv7xpLD/h2t-videos/`

| 分区 | 阶段内容 | 实机通过 | 发布视频键 | 录像文件 | 时长 | 真实存档零改动 |
| :--- | :--- | :---: | :--- | :--- | ---: | :---: |
| **S0** | 新档开场（0.1–0.5 与 0.5b 赫卡忒首夜抽样） | **6 / 6** | `mrun/s0` | `videos/mrun-20261202-202419-455879.mp4` | 165.2 s | `true` |
| **S1** | 十字路口（1.1–1.4：赫卡忒对白、本地换房、冥界出发、二夜解釜） | **4 / 4** | `mrun/s1` | `videos/mrun-20261202-202524-674047.mp4` | 47.0 s | `true` |
| **S2** | 冥界一夜（2.1–2.16：四区战斗、奖励笼、发条目标、四守卫、首胜回营与出口锁） | **19 / 19** | `mrun/s2` | `videos/mrun-20261203-012844-085924.mp4` | 861.6 s | `true` |
| **S3** | 地表开门（3.1–3.8 与 3.5b：赫尔墨斯、炼金、暗影烹饪、地表门与地表诅咒） | **9 / 9** | `mrun/s3` | `videos/mrun-20261203-015812-203010.mp4` | 144.4 s | `true` |
| **S4** | 莫洛斯与解咒（4.1–4.9：命运之书、莫洛斯入驻、带咒死亡、花园与解咒） | **9 / 9** | `mrun/s4` | `videos/mrun-20261203-021544-409669.mp4` | 250.8 s | `true` |
| **S5** | 地表一夜（5.1–5.11：埃费拉灵魂塔、四守卫、船舵投票、奥林匹斯宫殿回营） | **11 / 11** | `mrun/s5` | `videos/mrun-20261203-031820-746653.mp4` | 532.6 s | `true` |
| **S6** | 扎格列欧斯链与长矛（6.1–6.4：I_Story01、会面链 02..05、长矛世界库存与镜子锁） | **11 / 11** | `mrun/s6` | `videos/mrun-20261202-215440-274959.mp4` | 967.4 s | `true` |
| **S7** | 止风（7.1–7.7 含 7.1b：提丰对白、釜购止风、止风提丰掉神话进世界库存、地表门锁） | **8 / 8** | `mrun/s7` | `videos/mrun-20261202-222743-481790.mp4` | 713.6 s | `true` |
| **S8** | 止时（8.1–8.3：胜后克洛诺斯开场句、可买未买锁门、买止时各付原价解锁） | **3 / 3** | `mrun/s8` | `videos/mrun-20261202-222954-336501.mp4` | 111.7 s | `true` |
| **S9** | 终局与回忆（9.1–9.8：3相无限抗拒、06→席2扮克洛诺斯回忆房→恢复之家→塞勒涅） | **8 / 8** | `mrun/s9` | `videos/mrun-20261203-025513-942189.mp4` | 616.0 s | `true` |
| **S10** | 片尾（10.1–10.3：全端 694/694 行自然滚完、真结局回营、地表门解锁） | **3 / 3** | `mrun/s10` | `videos/mrun-20261202-232948-033227.mp4` | 1170.2 s | `true` |
| **S11** | 尾声（11.1–11.9：三设施/钓竿、主线送礼、8句尾声对白链、G区三房信物、命运三女神领奖） | **9 / 9** | `mrun/s11` | `videos/mrun-20261203-024230-769225.mp4` | 712.5 s | `true` |
| **X1–X5** | T10 多人专属边（倒地换房复活、掉线即时解投票、1:1 分票归发起者、中途加入缩放、代表席接管） | **5 / 5** | `mrun/x` | `videos/mrun-20261203-034041-250024.mp4` | 108.5 s | `true` |
| **合计** | **12 主线段 + 5 多人专属边** | **105 / 105** | **13 / 13** | 全部通过非黑帧校验、三端一致 | **6401.5 s** | **全部 `true`** |

---

## 2. 配套同步合入的核心架构与体验里程碑（与 M0 同主干）

除 23 个累加区段预设（`P3a`–`P5`、`P6_base`–`P11`）与 5 套正交实机脚本外，主干 `h2t-development` 已同步合入以下核心基础设施与实机验证录像：

- **原生输入加载器重建（`nativeinput`，`c62afd2`）**：全 6 战斗键真设备读回、访客任意主武器与真实 `Saved Games` 进程级重定向（21/21 实机 PASS）。
- **最小费用流串流调度（`netflow`，`ea666bb`）**：D074/D076 纯 Python 求解器 + `hub_stream` 优先级/抢占/共享编码缓存/聚合带宽配额。
- **语音字幕与锁操作过场同步边界（D093，`speechsync` `50b9a8e` + `cutscenebarrier` `4b96c5f`）**：
  - 非锁操作语音/字幕归纯可见性本地呈现（权威关字幕、访客按 `ev2 speech` 本地播放，录像 `speechsync/live`）；
  - 锁操作过场/Boss 开场与转阶段为全局同步屏障（锁怪锁输入、逐席 `watching`/`skipped`/`done` 广播、具名等待提示、D080 掉线豁免、不吞跳过输入，实机 49/49 PASS，录像 `cutscene/live`）。
- **独立分支伴生交付（D094 V1.1，`h2t-agentplayer` @ `90cf00b`）**：纯玩家零作弊 CLI、分贝过滤常驻录音流、注入 Skill 自主调思考深度 + 10 ms Steer 抢占的快慢双脑 Gemini 社区人设玩家 Agent（实机无作弊清房选领祝福录像 `agentplayer/live`）。

---

## 3. 实机全流程暴露并根治的 20 项真实联机缺陷（全配回归单测）

全流程真机 state-to-state 验收直接暴露并根治了 20 项单靠离线模拟难以发现的真实原版交互与引擎缺陷（前后半程合入时已对重叠处完成统一语义收敛）：

1. **哀悼原野 `Hades2.exe+0x29ed1a` 原生崩溃（`seat_world.lua`）**：修正单目标 `DestinationIds`、`NotifyOutsideDistanceAll` 保 `Id` 并在 `Destroy`/`Kill` 前 `CancelNotify`。
2. **长时服务 `status.txt` 32 位整数溢出与句柄泄漏（`hub_stream.lua`、`menu.lua`）**：累计字节数改用 `%.0f` 格式化，输出全量缓冲后再原子写入 `status.txt`。
3. **本地十字路口重装 50 s 队列拥堵与出口门锁刷新（`hub_local.lua`、`hub_mode.lua`、`hub_stream.lua`）**：个人 `CurrentRun` 拆为轻单元 `"Rp"` 并跳过多 MB 世界 `"R"`（重装由 ~50 s 降至 < 0.1 s），统一 `refreshHubExit` 刷新出口门状态。
4. **首遇祝福与混沌转化祝福（`TrialUpgrade`）共享拾取（`stock_reward.lua`、`stock_boon.lua`、`guest_boon.lua`）**：支持 `TransformingTraits`、回滚传 `SkipExpire=true`、主线首遇对话在 `RecordUse` 之前按原版顺序共享播放。
5. **开场房 `WaitUntilPickup=true` 与赫尔墨斯 `GiveLoot` 死锁（`reward.lua`、`stock_boon.lua`）**：挂钩 `CreateLoot` 即时登记免费分享并在 `firstClaim` 唤醒 `UIData.BoonMenuId`。
6. **Boss 尾对白/突发对白误触发 NPC 聚集死锁（`dialogue.lua`）**：限定仅在线席且 `actionSeat == by` 且 `OnUsedFunctionName == "UseNPC"` 才启用 TalkGather。
7. **斯库拉乐队联机缩放 50% 血条软锁（`enemy_scale.lua`）**：`LockEnemyScale` 后同步重算 `GroupMaxHealth`/`GroupHealth`。
8. **大釜烹饪完成本地领取（`guest_gate.lua`、`hub_claim.lua`、`world_purchase.lua`、`messages.lua`）**：新增 `cook` 权威路由，区分世界库存与出资席个人产物。
9. **满级主线送礼走团队事件（`guest_gate.lua`、`team_gift.lua`）**：将 `mainlineGift` 纳入 `Mainline.dialogues` 路由。
10. **离房期间 `SetupHeroForEnding` 漏清客机祝福（`seat_context.lua`）**：新增 `HERO_EVENTS_ALL_RUN` 覆盖 `betweenRooms` 退场的全部本夜英雄表。
11. **奥林匹斯宫殿阿波罗 `ActivatePalaceExitPoint` 误判为本地演出软锁（`talk_effects.py`、`talk_effects.lua`）**：`ProcessTextLines` 纳入 `WORLD_SINKS` 并重生成分类表（`--check` 通过）。
12. **回忆房换图期间残留线程过早 `UnlockRoomExits`（`room_sync_hook.lua`）**：拦截 `LoadMap -> StartRoomPresentation` 及 D036 barrier 期间的过早开门。
13. **尾声 `FatesDiscovered` 跨三房计数（`seat_fields.lua`、`seat_state.tsv`）**：`CurrentRoom.UsedBlockDeath` 改为房间级（保留 `MapState.UsedBlockDeath` 逐席）以支持 `SumPrevRooms=3`。
14. **其他 7 项细节修正**：`Hub_PreRun` 无名静态障碍物空判（`exit_door.lua`）、`hurt` 在 `ThreadInSeatContext` 执行 `Damage`（`authority-probe.lua`）、`P11a` 赫卡忒好感前置及对应生成器校验（`choice_gates.py`、`talk_effects.py`）等，详见两份分片报告。

---

## 4. 主干最终验证状态

- 生成器一致性：`python tools/research/talk_effects.py --check`（`talk effects current`）、`python tools/research/choice_gates.py --check`（`up to date`）。
- 合并后定向回归（`h2t-mrun-a` 合并 `h2t-development` 后）：**32 PASS, 0 FAIL, 0 SKIP**（含 130 项 `python/unittest` 及全部前半程/后半程/D093 回归测试）。
- 主干 `h2t-development` 最终全量回归（`python tests/all.py --tier all`，作业 `SVY02o1MB7tX`）：**114 PASS, 0 FAIL, 0 SKIP, 0 KNOWN-FAIL in 584.3s**（含全部离线与原版脚本本地测试、130 项 Python 单测、前后半程预设校验 `milestone_presets_a`/`b`、D070/D076 计算图与可串行化审计、D078/D079 去显示化等价、D088 闭包、D093 语音与过场同步屏障）。
