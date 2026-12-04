# Hades2Together

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-emerald.svg?style=flat-square)](LICENSE)
[![Free & Open Source](https://img.shields.io/badge/%E6%A8%A1%E7%BB%84%E6%9C%AC%E4%BD%93-%E6%B0%B8%E4%B9%85%E5%BC%80%E6%BA%90%E5%85%8D%E8%B4%B9-brightgreen.svg?style=flat-square)](LICENSE)
[![KOOK 社群](https://img.shields.io/badge/KOOK-%E5%8A%A0%E5%85%A5%E7%A4%BE%E7%BE%A4-7ccf35.svg?style=flat-square)](https://kook.vip/i2yuKt)

> **Shared-world online co-op & AI Companion Mod for *Hades II*** · **GNU GPLv3 永久开源免费**  
> 一人权威运行唯一原版冥界，默认推荐至多 4 名玩家（或你的 AI 搭档；**代码层不写死人数上限，可按配置突破**，更大规模联机可依托专用服务器端分担上下行扇出流量）通过计算图最小同步与原版引擎原生呈现实时共斗——完整实机跑通从三岔路口新档到真结局片尾与尾声全流程。

<p align="center">
  <a href="https://mugdxy.github.io/Hades2Together/">
    <img src="https://mugdxy.github.io/Hades2Together/assets/showcase-poster-1280.jpg" alt="Hades2Together v0.0.3 Dual-Player Showcase" width="100%" />
  </a>
</p>

<p align="center">
  <a href="https://mugdxy.github.io/Hades2Together/"><b>🌐 官网下载页与实机展示</b></a> ·
  <a href="https://mugdxy.github.io/Hades2Together/launcher/"><b>🚀 启动器使用指南</b></a> ·
  <a href="https://github.com/MuGdxy/Hades2Together/releases/latest"><b>📦 GitHub Releases</b></a> ·
  <a href="https://kook.vip/i2yuKt"><b>💬 加入 KOOK 社群</b></a> ·
  <a href="https://mugdxy.github.io/Hades2Together/tech/"><b>🧠 技术分享</b></a> ·
  <a href="https://mugdxy.github.io/Hades2Together/milestones/"><b>🎬 全流程实机画廊</b></a>
</p>

---

## 为什么你需要 Hades2Together

1. **联机玩家**：和好友一起探索冥界，或者带上你最好的 AI 搭档——**难道你不想展示一下自己和 Gemini / DeepSeek 的羁绊？**
2. **单机玩家**：一个人推图太安静？想在游玩时有人陪你聊剧情、分享和 NPC 越处越熟的共同记忆，一起协同构筑？
3. **小白玩家**：哪怕你从来没玩过 *Hades II* 或 Hades2Together，带上「向导型 AI 搭档」一路科普陪打，**它也会比原版 *Hades II* 还要容易上手**。
4. **高手玩家**：**难道你不想亲自指挥一支小队，靠跨席构筑连携打通最困难的模式？**

---

## 当前版本亮点（`v0.0.3` 已发布）

- **M0 全流程 15 章三人同开实机验证**：在「1 个专用权威服 + 2 个对等客机」下逐状态跳转通过全部 15 章主线（地下/地表全守卫、对白与过场屏障、片尾字幕与尾声），严守 D040 零持久化与零平台副作用（`13/13` 真实存档零改动）。
- **第一性原理 · 计算图最小同步与零 Hack 核心**：
  - 协程级席位上下文轮换（`SeatContext`），同一份原版脚本平等服务每一席；
  - 954 节点计算图最小可见性割集 + 客机纯状态推导原版呈现（`PresMirror`）+ 统一 `Barrier` / `Consensus` 原语；
  - 客机原生手柄本席预测（绝对朝向收敛零自转）与原生进房演出干净收尾。
- **纯玩家快慢双脑 AgentPlayer（零作弊实机验收）**：
  - 快脑高频实时操作 + 慢脑异步战术决策与 `Steer` 事件抢占；
  - MOBA/RTS 整房静态地形 2D 网格 A* 寻路 + 严格视口内动态感知与 8 方向障碍雷达；
  - 支持按席位自由定制人格与战斗风格（如旗舰实机 `Run 11f` 展示的 **「近战平 A 萌新星光 × 远程法阵控场向导墨渊」**），配备页顶 `Overlay` 常驻实时思考字幕与中文名牌。

---

## 路线图预告（V4 → V5 → V6 Roadmap Preview）

> 以下为正在整合与规划中的下一阶段蓝图，模组本体及本地/P2P 联机坚持永久免费开源：

### 🔹 V4（`v0.0.4`）· Steam 一键开黑、文字带宽全员语音与长期记忆生态
- **Steam 好友邀请 + Valve SDR 免费中继**：原生挂载 Steam Lobby 与 `ISteamNetworkingSockets`，免公网 IP、免端口映射，点开邀请链接即可公网直连好友。
- **文字带宽级全员语音互通（无 Agent 亦可用）**：
  - 每个客户端内置零显存纯 CPU 流式语音转文字（`sherpa-onnx`）与本地小模型语音合成（独显 `Qwen3-TTS` VoiceDesign / 纯 CPU `Kokoro-82M` / `edge-tts` 回退）；
  - 默认**关闭原始音频流传输**（零带宽负担、零 KOOK/Discord 串音），进房仅同步几十字节的**声线 Prompt**，全队即可听到一致声线；
  - 开放纯数据 **`h2t-voice-prompt-v1`** 声线包标准：支持从官方 GitHub Release 或任意社区仓库一键拉取、官网在线试听与自定义捏声。
- **慢脑异步联网查攻略（Wiki）与长期记忆工作区**：
  - 战斗/选祝福间隙后台异步查 Wiki（带本地 SQLite 缓存），不阻塞实时操作；
  - 跨局 Markdown 长期记忆工作区：支持 Zip 安全导入导出、游戏存档时**自动推送至 Git PR 分支**（支持用户 Squash Merge 并删分支控制仓库体积；同步失败自动触发慢脑人设事件安抚）。
- **玩家等价全可观测工具与沉浸式交互**：
  - 凡玩家自己在游戏里能查看的一切合法信息（队友当前祝福三选一、实时血蓝/键位绑定、钱包材料与队友实时位置），Agent 均可按需只读查询——既能秒答“为什么我放不出技能→啊你蓝空了！”，也能听懂“你过来一下 / 离我远点防 AOE / 帮我控怪 / 陪我去码头钓鱼”等活人指令。
- **多人角色外观与席位辨识（换装贴图 + 描边）**：
  - 基于原版 `GrannyTexture` 内置 **9 套外观皮肤**（默认装 + 8 套阿拉克涅礼服贴图）+ 每席专属角色轮廓描边色与脚底席位环，多人混战一秒分辨自己与队友（V5/V6 进一步开放同骨骼自定义 3D 外观包标准）。

### 🔹 V5（`v0.0.5`）· 无头权威端与跨平台 Rust/Tauri 2 启动器（CLI-First）
- **无头专用权威端（Headless Authority）**：通过 C++20 图形/贴图/音频轻量空实现大幅压降显存与冷启动耗时（严守绝不拆壳、绝不绕过任何 DRM 红线），支持单机后台一键开房（AI 队友客机默认低画质静音省显存，也支持主播一键切高画质有声）以及云端常驻休眠唤醒网关。
- **Rust + Tauri 2 跨平台启动器（Windows / Steam Deck / macOS）**：
  - 严格采用 **CLI-First / MVP 分层架构**（`h2t-core` → 完整 Unix 风格 `--help` + `--json` 的独立 `h2t-cli` → `h2t-launcher` 薄 GUI 外衣）；
  - 所有功能先落地干净 CLI（方便未来玩家自己的个人 Agent 一键安装、配声线、开房、邀好友），再由轻量 Tauri 2 桌面端（~10 MB）统一承接 Steam 邀请/入房、AI 队友配置、声线商店与长期记忆管理。

### 🔹 V6（远期探索）· 多周目「活人冥界（Living Crossroads）」
- **一周目**：100% 忠实保留 Supergiant 原版主线剧情、配音与结局，零剧透、零破坏原版任务链。
- **二周目及以后**：在尊重原版人物性格、关系与世界观的前提下，尝试由 Agent 扮演三岔路口与奥林匹斯的各位 NPC（复用原生 `DisplayTextLine` 动态立绘表情切换与原创 VoiceDesign 声线，绝不克隆原配音演员声音），带着一周目与历局共同记忆，与玩家、联机好友及 AI 队友展开永不枯竭的多人多轮自由对话与动态互动。

---

## 开发文档与测试（见 `h2t-development` 分支）

完整源码、架构文档与自动化测试套件维护在 [`h2t-development`](https://github.com/MuGdxy/Hades2Together/tree/h2t-development) 分支：

- [架构设计](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/architecture.md) · [模块边界](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/modules.md) · [路线与 M0 报告](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/roadmap.md)
- [访客视图](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/guest-view.md) · [三实例验证](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/trio.md) · [测试原则](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/testing.md) · [AgentPlayer 实证报告](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/research/agent-player-v1.md)

```powershell
# 在 h2t-development 分支根目录运行离线全量测试（当前 66 PASS + 63 AgentPlayer/OBS PASS）
python tests/all.py --tier offline
python -m unittest tests/test_agent_player.py tests/test_media_obs.py
```

---

## 开源协议与免费承诺

- **模组本体永久免费开源**：本项目采用 **[GNU General Public License v3.0 (GPLv3)](LICENSE)** 开源协议，并附带针对 *Hades II* 游戏本体、Steamworks/EOS 运行库与 Hell2Modding 加载器的 **[GPLv3 第 7 条链接豁免](LICENSE-EXCEPTION.md)**。
- 任何基于本模组的修改与再分发都必须遵循 GPLv3 同步开源；模组本身及本地/P2P 联机永不收费。
- 本项目为非官方社区模组，不分发任何 *Hades II* 原版游戏文件，所有联机玩家均需拥有正版 *Hades II*。
