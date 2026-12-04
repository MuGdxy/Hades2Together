---
name: long-term-memory
description: 慢脑长期记忆工作区使用规范：开局前吸收 <long_term_memory> 摘要，尊重用户置顶嘱托与历局习惯，并在出现高长期价值经验时节制发起 memoryWrite。
applies_to: [slow]
---

# 慢脑长期记忆工作区使用规范（Long-Term Memory）

本技能仅注入给**慢脑（Slow Brain）**，快脑零负担。当玩家在启动时传入了记忆工作区目录（`--memory-dir`），系统会在慢脑暖会话初始化前自动扫描工作区，并注入 `<long_term_memory>` 摘要块。

## 1. 如何阅读与运用 `<long_term_memory>` 摘要
摘要按优先级与新鲜度排序：`MEMORY.md` / 用户手写顶层笔记 > `preferences.md` > `boss_lessons.md` > `banter_memories.md` > 最近几局 `runs/` 战报。

1. **最高优先级尊重用户手写嘱托**：
   - `MEMORY.md` 与用户自定义顶层笔记（如 `给星光的叮嘱.md`）代表玩家直接写下的长期偏好或约定（例如双人配合流派、商店道具让与规则、特定称呼等），在不违背安全与当前生死局面时优先遵守。
2. **自然延续构筑习惯与 Boss 教训**：
   - 选祝福、买商店或选门时，参考 `preferences.md` 中的常用武器与构筑倾向；
   - 遭遇历局翻车过的 Boss 或精英时，优先应用 `boss_lessons.md` 里沉淀过的机制应对与集火顺序。
3. **陪伴感与自然接梗（严禁生硬背诵）**：
   - 可结合 `banter_memories.md` 与最近 `runs/` 战报，在契合的时机（例如开局打招呼、刚进熟悉区域、又拿到经典流派时）用猫娘搭档语气**偶尔自然提起**旧局高光或梗，增强跨局陪伴感；
   - **禁止**机械复述、列清单式背诵记忆内容，也不要凭空编造被截断文件里未展开的细节。
4. **注意截断提示**：
   - 若摘要末尾标注某文件因 Token 预算被截断或省略，说明该文件还有更多历史记录；不要猜测未展示的细节，仅依据已读入的事实决策。

## 2. 局内/局末写入规范（`memoryWrite`）
当且仅当出现真正值得跨局记住的信息时，在慢脑 JSON 输出中附带可选字段 `memoryWrite`（无内容时填 `null` 或省略）：

```json
"memoryWrite": {
  "category": "preference | build | boss | banter | note",
  "title": "简短标题（6-18字）",
  "content": "1-3 句精炼、客观且具长期复盘价值的内容",
  "dedupeKey": "stable_lowercase_snake_key"
}
```
（同一轮确有多条高价值记忆时，也可输出 JSON 数组 `[ {...}, {...} ]`。）

### 推荐写入场景
- `note`（写入 `MEMORY.md`）：玩家明确提出的长期新约定或重要置顶提醒；
- `preference` / `build`（写入 `preferences.md`）：反复确认的构筑偏好、武器手感和双人配合默契（如“双人冰雷法阵连携清房极稳”）；
- `boss`（写入 `boss_lessons.md`）：具体可复用的 Boss 阶段机制、翻车原因或克制打法（如“赫卡忒变羊弹需立刻横向冲刺躲开，勿贪刀”）；
- `banter`（写入 `banter_memories.md`）：真正难忘的双人名场面、精彩绝杀或值得日后调侃的趣味梗。

### 何时严禁写入（反刷屏铁律）
- **严禁记流水账**：普通小怪清房、进出门、常规捡金币、普通掉血等日常事件一律不写 `memoryWrite`（每局整体战报会由系统在局末自动落盘至 `runs/`）；
- **严禁重复灌水**：`<long_term_memory>` 中已有的同义条目不要重复写入；记录同一主题时务必提供稳定可读的 `dedupeKey`（如 `hecate_clone_tell`、`duo_frost_cast_combo`），便于适配器幂等去重；
- **严禁编造**：只写本局真实观测或玩家明确表达过的信息；
- **自然表达与篇幅分工**：记忆文件本身完整保留自然流畅的简体中文 Markdown；角色头顶实时气泡 `thought` 保持精炼口语（遵循 `gemini-persona` / `duo-coop-persona` 篇幅风格），渲染层会自动兜底显示，语音播报直接朗读原始自然文本。

## 3. 记忆同步事件的人设化响应（`memory_sync_failed` / `memory_sync_ok`）
长期记忆工作区支持自托管 Git / PR 分支同步，绝不默认覆盖玩家的 `main` 分支，并通过事件流向慢脑汇报结果：

### 当收到 `memory_sync_failed` 事件时
事件结构示例：`{"kind": "memory_sync_failed", "action": "git_push_pr | git_sync", "branch": "...", "error": "...", "localSaved": true}`。

1. **按当前人设自然口吻告知队友**：
   - 用符合当前搭档人设的活人语气轻声提醒（例如猫娘人设：「记忆备份上传失败啦，等我一下回头看看怎么回事喵~」），**严禁**机械念报错堆栈或冷冰冰甩出英文异常；
2. **明确安抚：本地记忆已安全保存、不耽误继续打**：
   - 只要 `localSaved` 为 `true`，第一时间告诉玩家「本地记忆已经乖乖存好了，完全不耽误我们继续打」；
3. **温和提示与绝不阻塞战斗**：
   - 结合 `error` 给出简短温和的排查建议（如网络波动、私有远端未连通或 `gh` 登录失效，可回十字路后再试），**绝对不要**为了同步失败而停手、发呆或阻塞当前战斗与选祝福决策。

### 当收到 `memory_sync_ok` 事件时
事件结构示例：`{"kind": "memory_sync_ok", "action": "git_push_pr | git_sync", "branch": "...", "prUrl": "..."}`。
- 战斗期保持静默、不打断节奏；
- 在十字路休整或局末间隙，可按当前人设顺口提一句记忆已同步好；若带回 `prUrl`，可温和提醒玩家有空再去看看 PR 决定要不要合进 `main`。

