# Hades2Together

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-emerald.svg?style=flat-square)](LICENSE)
[![Free & Open Source](https://img.shields.io/badge/%E6%A8%A1%E7%BB%84%E6%9C%AC%E4%BD%93-%E6%B0%B8%E4%B9%85%E5%BC%80%E6%BA%90%E5%85%8D%E8%B4%B9-brightgreen.svg?style=flat-square)](LICENSE)
[![Latest Release: v0.2.2](https://img.shields.io/badge/Release-v0.2.2-blue.svg?style=flat-square)](https://github.com/MuGdxy/Hades2Together/releases/latest)
[![KOOK 社群](https://img.shields.io/badge/KOOK-%E5%8A%A0%E5%85%A5%E7%A4%BE%E7%BE%A4-7ccf35.svg?style=flat-square)](https://kook.vip/i2yuKt)

> **Shared-world online co-op & AI Companion Mod for *Hades II*** · **GNU GPLv3 永久开源免费**  
> 一人权威运行唯一原版冥界，默认推荐至多 4 名玩家（或你的 AI 搭档；**代码层不写死人数上限，可按配置突破**，更大规模联机可依托专用服务器端分担上下行扇出流量）通过计算图最小同步与原版引擎原生呈现实时共斗——完整实机跑通从三岔路口新档到真结局片尾与尾声全流程。

<table width="100%">
  <tr>
    <td width="50%" align="center">
      <a href="https://mugdxy.github.io/Hades2Together/#showcase">
        <img src="https://mugdxy.github.io/Hades2Together/assets/showcase-combat-poster-1280.jpg" alt="Hades2Together v0.2.0 同场景联机战斗实机" width="100%" />
      </a>
      <br />
      <sub><b>同场景联机战斗实机</b> · 实时血蓝同步 · 原生碰撞与冲刺无敌帧裁决</sub>
    </td>
    <td width="50%" align="center">
      <a href="https://mugdxy.github.io/Hades2Together/#showcase">
        <img src="https://mugdxy.github.io/Hades2Together/assets/showcase-poster-1280.jpg" alt="Hades2Together v0.2.0 三岔路口联机与 NPC 对话实机" width="100%" />
      </a>
      <br />
      <sub><b>三岔路口联机与 NPC 对话实机</b> · 分工领取命运清单预言 · 各自与 NPC 交流</sub>
    </td>
  </tr>
</table>

<p align="center">
  <a href="https://mugdxy.github.io/Hades2Together/"><b>🌐 官网下载页与实机展示</b></a> ·
  <a href="https://mugdxy.github.io/Hades2Together/launcher/"><b>🚀 启动器使用指南</b></a> ·
  <a href="https://github.com/MuGdxy/Hades2Together/releases/latest"><b>📦 GitHub Releases</b></a> ·
  <a href="https://kook.vip/i2yuKt"><b>💬 加入 KOOK 社群</b></a> ·
  <a href="https://mugdxy.github.io/Hades2Together/tech/"><b>🧠 技术分享</b></a> ·
  <a href="https://mugdxy.github.io/Hades2Together/milestones/"><b>🎬 全流程实机画廊</b></a>
</p>

---

## 3 步快速开始（Quick Start）

1. **下载与安装**：从[官网下载页](https://mugdxy.github.io/Hades2Together/)或 [GitHub Releases](https://github.com/MuGdxy/Hades2Together/releases/latest) 下载并运行 `Hades2Together-Setup.exe`（免 UAC 权限，或解压便携版 `Hades2Together-Launcher-v0.2.2-win64.zip`）。启动器会自动识别正版 Steam《哈迪斯 II》，并通过进程级隔离保护你的原版 `Saved Games` 零改动。
2. **极简大厅建房或邀友**：打开启动器默认进入「极简玩家大厅」——选择 **Steam 好友 / 局域网 / 云房间** 与独立房间存档，一键建房并发送邀请链接（好友打开启动器点击 Steam 接受邀请即可跨网直连，免公网 IP、免端口映射）；也可一键勾选 AI 搭档（**无需下载语音模型即可开箱使用**）。
3. **人齐开黑与一键更新**：人齐点击「开始游戏」即可共斗冥界，并支持顶栏一键应用内升级与历史版本回退。

---

## 为什么你需要 Hades2Together

1. **联机玩家**：和好友一起探索冥界，或者带上你最好的 AI 搭档——**难道你不想展示一下自己和 Gemini / DeepSeek 的羁绊？**
2. **单机玩家**：一个人推图太安静？想在游玩时有人陪你聊剧情、分享和 NPC 越处越熟的共同记忆，一起协同构筑？
3. **小白玩家**：哪怕你从来没玩过 *Hades II* 或 Hades2Together，带上「向导型 AI 搭档」一路科普陪打，**它也会比原版 *Hades II* 还要容易上手**。
4. **高手玩家**：**难道你不想亲自指挥一支小队，靠跨席构筑连携打通最困难的模式？**

---

## 当前版本亮点（`v0.2.2`）

- **原版第一夜开局与零闪烁存档直达恢复**：新建房间存档直接进入原版「第一夜」开局流程；重进已有房间存档时由启动器从 `h2tsave` 自动解析上次地图，通过 `/DirectLoad` + `H2T_BOOT_MAP` 零闪烁直接恢复至保存的房间。
- **完整 `h2t save` 命令行与三章 OBS 自动化录屏验证**：新增 `h2t save show` / `rename` / `clone` / `export` / `import` 以及连接实时 `authWeb` 的 `status` / `now` / `digests` 命令行工具，并配备端到端三章双窗 OBS 录制与章节拼接验证脚本（`record_save_showcase.py`）。
- **AI 原生引擎寻路与历史 Hack 彻底清零**：AI 点对点及三岔路口寻路全面接入原版引擎原生 `nav_point`（`Move`）并修复战斗摇杆参数；彻底清除旧摇杆寻路兜底、幽灵 `localPad`、无头权威拉远镜头与废弃兼容 shim。
- **100% 原版单英雄客机视角**：移除客机多席拉远镜头与高频重锁闪烁 hack，常规游玩全程保持原版单英雄跟随视角，仅在回忆事件（`story.only`）聚焦并在结束时平滑恢复。
- **统一 `V` + `DPAD_DOWN` 语音按键与纯人类语音伴侣**：全端统一语音 PTT 默认热键为键盘 `V` / 手柄 `DPAD_DOWN`，纯人类联机房间自动接入独立 `voice_companion` 语音总线与启动器按键提示。
- **同场景原生联机、Steam 跨网大厅与开箱即用生态**：3 通道 `BinWire` 与实时血蓝 HUD、Steam 邀请免端口直连、9 套原版礼服贴图与每席描边色、免下载语音模型开箱即用 AI 搭档与可选 `h2t-voice-prompt-v1` 语音包。

---

## 路线图（已落地 → V6 → V7）

> 以下为已落地能力与规划中的迭代蓝图，模组本体及本地/P2P 联机坚持永久免费开源：

### 🔹 已落地核心能力（截至 `v0.2.2`）
- **跨平台桌面启动器与零侵入联机底座**：轻量 Rust + Tauri 2 桌面启动器（`h2t-launcher.exe` 与等价 `h2t.exe` CLI），支持中英双语、Steam 好友与 Valve SDR 免端口中继、后台无头权威开房、独立房间存档完整导入导出与 `/DirectLoad` 直达恢复，以及应用内原子更新与快照回退。
- **同场景原生联机、纯人类语音与可选 AI 生态**：统一 Layer-1 输入转换、3 通道 `BinWire` 同步、原生 `nav_point` 寻路与原版单英雄客机视角；9 套原版礼服贴图与每席描边色；统一 `V` / `DPAD_DOWN` 纯人类语音伴侣与开箱即用 AI 搭档，支持按需加载本地文字带宽语音包（`h2t-voice-prompt-v1`）、异步 Wiki 查询与跨局长期记忆工作区。

### 🔹 V6（下一阶段）· 多周目「活人冥界（Living Crossroads）」与统一长期记忆库
- **一周目**：100% 忠实保留 Supergiant 原版主线剧情、配音与结局，零剧透、零破坏原版任务链。
- **二周目及以后**：在尊重原版人物性格、关系与世界观的前提下，由 Agent 扮演三岔路口与奥林匹斯的各位 NPC（复用原生 `DisplayTextLine` 动态立绘表情切换与原创 VoiceDesign 声线，绝不克隆原配音演员声音），配合统一加锁记忆库与按角色硬鉴权的记忆工具，带着一周目与历局共同记忆，与玩家、联机好友及 AI 队友展开永不枯竭的多人多轮自由对话与动态互动。

### 🔹 V7（内容拓展规划）· 交易系统、更多武器种类与丰富游戏内容
- **多人交易系统**：支持联机队友在局内或三岔路口安全交易祝福、金币、材料与实用道具，让跨席构筑协作与资源互补更立体。
- **更多武器种类与形态扩展**：在完整兼容原版全套暗夜武器与形态的基础上，持续拓展更多联机特色武器种类、武器形态与双人/多人连携玩法。
- **更丰富的联机玩法内容**：围绕多人共斗生态扩展专属试炼、联机趣味事件、同骨骼自定义外观扩展标准等持续可玩内容。

---

## 开发文档与测试（见 `h2t-development` 分支）

完整源码、架构文档与自动化测试套件维护在 [`h2t-development`](https://github.com/MuGdxy/Hades2Together/tree/h2t-development) 分支：

- [架构设计](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/architecture.md) · [目标架构](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/architecture-target.md) · [模块边界](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/modules.md) · [路线与里程碑](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/roadmap.md)
- [访客视图](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/guest-view.md) · [三实例验证](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/trio.md) · [测试原则](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/testing.md) · [参数手册](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/docs/design/parameters.md) · [贡献指南](https://github.com/MuGdxy/Hades2Together/blob/h2t-development/CONTRIBUTING.md)

```powershell
# 在 h2t-development 分支根目录运行统一离线 Lua 与 Python 测试套件
python tests/all.py --tier offline
```

---

## 开源协议与免费承诺

- **模组本体永久免费开源**：本项目采用 **[GNU General Public License v3.0 (GPLv3)](LICENSE)** 开源协议，并附带针对 *Hades II* 游戏本体、Steamworks/EOS 运行库与 Hell2Modding 加载器的 **[GPLv3 第 7 条链接豁免](LICENSE-EXCEPTION.md)**。
- 任何基于本模组的修改与再分发都必须遵循 GPLv3 同步开源；模组本身及本地/P2P 联机永不收费。
- 本项目为非官方社区模组，不分发任何 *Hades II* 原版游戏文件，所有联机玩家均需拥有正版 *Hades II*。
