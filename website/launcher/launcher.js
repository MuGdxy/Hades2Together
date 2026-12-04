import { buildStateHash, getInitialLanguage, saveLanguage } from "../assets/spoilers.js";

const copy = {
  en: {
    pageTitle: "Launcher Guide | Hades2Together",
    skip: "Skip to content",
    navHome: "Downloads",
    navWorkflows: "Launcher Guide",
    navCliRef: "CLI Reference",
    navTech: "Tech",
    navMilestones: "M0 Milestones",
    back: "Back to downloads",
    heroEyebrow: "V0.1.0 DESKTOP LAUNCHER",
    heroTitle: "Hades2Together Launcher Guide",
    heroDesc: "Click-to-play desktop launcher for Steam co-op, AI companion presets, 9 retail costumes, open voice packs, and self-healing bug reports. Check \"Show CLI commands\" anytime if you use terminal scripts or personal AI Agents.",
    toggleCliLabel: "Show CLI commands (developers & AI Agents)",
    heroDownloadCta: "Download for {os}",
    heroDownloadReady: "Download for {os} ({tag})",
    heroDownloadFallback: "Download {tag}",
    heroWorkflowsCta: "Browse 6 GUI × CLI Workflows",
    heroRefCta: "Full CLI Command Table",
    statBinValue: "4.2 MB + 11.3 MB",
    statBinLabel: "Standalone h2t.exe CLI & Tauri 2 desktop GUI",
    statPlatformValue: "Win / Deck / macOS",
    statPlatformLabel: "Cross-platform Rust workspace, zero Node runtime needed",
    statPresetsValue: "3 Built-in",
    statPresetsLabel: "guide-newcomer · guide-veteran · rookie AI presets",
    statGuardValue: "Exit 4 / Exit 5",
    statGuardLabel: "Hard Saved Games protection & explicit install consent",
    jump1: "Host & Steam Invite",
    jump2: "3 AI Presets",
    jump3: "Antigravity Prompt",
    jump4: "9 Costumes & Outlines",
    jump5: "Open Voice Packs",
    jump6: "Memory & Debug-to-PR",
    p1Tag: "01 · STRICT CLI-FIRST (D116)",
    p1Title: "100% Parity Between GUI & CLI",
    p1Body: "Every action in the Tauri 2 UI delegates directly to h2t-core—the same core compiled into h2t.exe. Append --dry-run --json to preview exact process launch arguments before running anything.",
    p2Tag: "02 · PURE HUMAN CO-OP ZERO BLOAT",
    p2Title: "AI Runtime Only Asked On Demand",
    p2Body: "Steam invites, headless background hosting, 9 retail costumes, and text-bandwidth voice work without any AI CLI installed. Antigravity download is only prompted if you click an Agent feature.",
    p3Tag: "03 · SAVED GAMES HARD GUARD",
    p3Title: "Real Saves Never Touched",
    p3Body: "All launcher configs, voice packs, and Agent memories live in an isolated user folder. Pointing --config-dir at Saved Games\\Hades II is refused deterministically with exit code 4.",
    guiPaneLabel: "Desktop GUI (h2t-launcher.exe)",
    cliPaneLabel: "Equivalent CLI (h2t.exe)",
    zoomHint: "Click to zoom",
    copyBtn: "Copy",
    copiedBtn: "Copied",
    closeBtn: "Close",

    w1Step: "WORKFLOW 01 · ROOM HOSTING & STEAM INVITE (D108 / D111)",
    w1Title: "Host a Room, Send Steam Friend Invites, or Join with One URI",
    w1Desc: "Pick Steam Friends / Valve SDR, Cloud Headless Join Code, or LAN TCP. Enabling -WithClient launches a hidden low-VRAM headless authority in the background while opening your full-graphics client automatically. AI teammate windows default to low graphics and muted audio (/DisableAudio=true) to save GPU/VRAM.",
    w1GuiSub: "Tab 1: Host Plan & URI Join",
    w1Alt: "Hades2Together Launcher Room Host and Steam Invite GUI screenshot",
    w1Note1: "Check -WithClient for one-click local hosting without needing a second Steam account.",
    w1Note2: "Leave AI High Graphics & AI Audio unchecked during normal play to keep AI windows lightweight and silent; toggle both on for streamer split-screen recording.",
    w1Note3: "Paste any steam://joinlobby/1145350/... or h2t://join?... link on the right to validate and launch straight into a friend's lobby.",
    w1Tip: "Tip: Add --ai-high-graphics --ai-audio to `h2t room host` when recording side-by-side showcase footage.",

    w2Step: "WORKFLOW 02 · BUILT-IN AI TEAMMATE PRESETS (D116 / D117)",
    w2Title: "Three Built-in Personas: Newcomer Guide, Veteran Guide & Rookie",
    w2Desc: "Switch between three tailored AI companion personas out of the box—each with zero font-atlas restrictions and full JSON/Markdown export so you can customize prompts freely.",
    w2GuiSub: "Tab 2: AI Companion Presets & Launch Plan",
    w2Alt: "Hades2Together Launcher 3 built-in AI companion presets GUI screenshot",
    w2Note1: "guide-newcomer: For players who have never played Hades II—explains HP/Mana, Cast, Dash, keybinds, gods, and bosses gently from scratch.",
    w2Note2: "guide-veteran: For Hades veterans new to Hades2Together—skips basic controls and focuses on exit votes, per-seat wallets, 80% aggro pull, and cross-seat Origination combos.",
    w2Note3: "rookie: Curiously explores beside veteran players with zero world-lore injection—re-experience the Underworld through fresh eyes.",
    w2Tip: "Tip: Export any preset via `h2t agent presets export <id> --format md` to edit your own companion prompt.",

    w3Step: "WORKFLOW 03 · ON-DEMAND ANTIGRAVITY INSTALL PROMPT (D116)",
    w3Title: "Zero Silent Downloads: Consent Modal When Clicking Agent Features",
    w3Desc: "Antigravity has lifted Hong Kong region restrictions, so the launcher can download and install it for you automatically—but only when you click an Agent feature while no Agent CLI is detected, and only after you explicitly click confirm.",
    w3GuiSub: "On-demand Modal: 3-Button Confirmation",
    w3Alt: "Hades2Together Launcher on-demand Antigravity download confirmation modal screenshot",
    w3Note1: "Pure human co-op never triggers this dialog—play with Steam friends with zero AI dependencies.",
    w3Note2: "Three clear choices: [Auto-download & install Antigravity], [Use another installed CLI / manual config], or [Not now].",
    w3Note3: "If network/region blocks direct download, the installer gracefully falls back to opening the official download URL without freezing the launcher.",
    w3Tip: "CLI consent gate: running `h2t agent runtime install --runtime antigravity` without `--yes` never touches the network and returns exit code 5 (awaiting_confirmation).",

    w4Step: "WORKFLOW 04 · 9 RETAIL COSTUMES & SEAT OUTLINES (D120)",
    w4Title: "Distinct Per-Seat Looks with Zero External Art Assets",
    w4Desc: "Keep track of everyone in chaotic boss fights by pairing Melinoe's 9 retail GrannyTexture costumes (Default + 8 Arachne silk dresses) with 8 vivid outline tints (or custom #RRGGBB) and a subtle under-foot seat ring.",
    w4GuiSub: "Tab 3: Costumes, Outline Tints & 8-Seat Cycle",
    w4Alt: "Hades2Together Launcher D120 9 retail costumes and outline tints GUI screenshot",
    w4Note1: "Supports default + arachne_a through arachne_h across all weapon animations, while real in-run Arachne dress traits keep gameplay precedence.",
    w4Note2: "The right panel shows the automatic 8-seat color/costume cycle (scales cleanly beyond 4 players).",
    w4Note3: "Toggle seatRing anytime if you prefer outlines and dresses only.",
    w4Tip: "Tip: Pass `--tint \"#C084FC\"` to set any custom hex outline color from the CLI.",

    w5Step: "WORKFLOW 05 · TEXT-BANDWIDTH PARTY VOICE & OPEN PACKS (D114)",
    w5Title: "Open h2t-voice-prompt-v1 Voice Packs & Live Schema Validator",
    w5Desc: "Even in zero-Agent human parties, clients default to ultra-low-bandwidth text speech (local CPU ASR → text stream → local Qwen3-TTS / Kokoro / Edge playback). Inspect built-in voice packs, pick playbackMode, or paste any community *.voice.json to verify its deterministic SHA-256 voiceHash.",
    w5GuiSub: "Tab 4: 4 Official Voice Packs & JSON Validator",
    w5Alt: "Hades2Together Launcher D114 open voice prompt packs GUI screenshot",
    w5Note1: "Four official packs included (bright_companion, calm_tactician, moyuan_guide, starlight_catgirl) with byte-identical voiceHash parity between Rust and Python.",
    w5Note2: "Three playback modes: agents_only (default), everyone (full party voice-to-persona TTS), or off.",
    w5Note3: "Community pack imports strictly guard against Zip-Slip, symlinks, duplicate JSON keys, and non-JSON executables.",
    w5Tip: "Tip: `h2t voice fetch` automatically rewrites GitHub blob URLs to raw HTTPS links and verifies the schema before saving.",

    w6Step: "WORKFLOW 06 · LONG-TERM MEMORY & DEBUG-TO-PR (D113 / D121)",
    w6Title: "Self-Hosted Memory Vault & Consent-Gated Self-Healing Debug",
    w6Desc: "Manage your AI teammate's persistent Markdown memory workspace (Zip backup/restore and Git PR branch sync without ever overwriting main) and capture scrubbed black-box bug reports in one click.",
    w6GuiSub: "Tab 5: D113 Memory Workspace & D121 Debug-to-PR",
    w6Alt: "Hades2Together Launcher D113 Memory Workspace and D121 Debug-to-PR bridge GUI screenshot",
    w6Note1: "Memory Push-PR always creates a reviewable branch—never force-pushes or overwrites your main branch.",
    w6Note2: "Debug player profile (default) asks before spending autofix tokens, previews the scrubbed payload before upload, and exports an anonymous .patch or issue-bundle .zip when no GitHub account is logged in.",
    w6Note3: "Debug developer profile runs full isolated autofix + regression gate + Draft PR automatically during dev testing.",
    w6Tip: "Tip: Every bridge command supports `--dry-run --json` so both humans and Agents can inspect exact Python arguments before execution.",

    refEyebrow: "COMPLETE UNIX CLI CONTRACT",
    refTitle: "h2t Command Matrix & Deterministic Exit Codes",
    refIntro: "Run `h2t --help` or `h2t <group> <action> --help` for full option docs and copyable examples across all 38 subcommands.",
    thGroup: "Command Group",
    thSub: "Subcommands",
    thPurpose: "Purpose & Notes",
    rEnv: "Auto-detect Steam Hades II path (libraryfolders.vdf / registry / Deck / macOS) or apply --game-dir override",
    rConfig: "Inspect, initialize, and atomically persist isolated launcher config (never inside Saved Games)",
    rRoom: "Build headless authority + client launch plans, generate steam:// & h2t:// invites, parse join URIs",
    rAgent: "List/show/export/import 3 built-in personas, check/install Agent runtimes with consent, plan AI launches",
    rApp: "List and configure D120 9 retail costumes, 8 named tints or #RRGGBB hex, and seatRing",
    rVoice: "List, strictly validate, safely import/fetch community h2t-voice-prompt-v1 packs, equip & set playbackMode",
    rMem: "Bridge to D113 memory_workspace.py: status, Zip export/import, and non-destructive Git Push-PR",
    rDbg: "Bridge to D121 tools/debug_agent/cli.py: player consent mode, developer autofix Draft PR, offline patch export",
    ex0Title: "Exit 0 · OK",
    ex0Desc: "Command succeeded (valid JSON emitted with --json).",
    ex2Title: "Exit 2 · Usage / Schema",
    ex2Desc: "Invalid CLI flags, URI syntax, or h2t-voice-prompt-v1 validation error.",
    ex4Title: "Exit 4 · Saved Games Guard",
    ex4Desc: "Refused path pointing inside real Saved Games\\Hades II.",
    ex5Title: "Exit 5 · Consent Required",
    ex5Desc: "Runtime install or debug upload paused awaiting explicit --yes confirmation.",
    footer: "Hades2Together · GNU GPLv3 Free & Open Source Forever · Unofficial community mod for Hades II",
    sourceAction: "Source on GitHub",
  },
  "zh-CN": {
    pageTitle: "启动器使用指南｜Hades2Together",
    skip: "跳到主要内容",
    navHome: "返回下载页",
    navWorkflows: "使用指南",
    navCliRef: "CLI 命令速查",
    navTech: "技术分享",
    navMilestones: "M0 剧情验收",
    back: "返回下载页",
    heroEyebrow: "V0.1.0 跨平台桌面启动器",
    heroTitle: "Hades2Together 启动器使用指南",
    heroDesc: "打开桌面启动器即可一键完成 Steam 好友开黑、选择 AI 搭档人格、更换 9 套原版礼服与声线包。如果你是开发者或需要个人 Agent 通过命令行操作，可随时勾选下方显示 CLI 命令。",
    toggleCliLabel: "显示 CLI 命令行（供开发者 / 个人 Agent）",
    heroDownloadCta: "立即下载 {os} 版",
    heroDownloadReady: "立即下载 {os} 版（{tag}）",
    heroDownloadFallback: "立即下载 {tag}",
    heroWorkflowsCta: "查看 6 大功能图文与命令",
    heroRefCta: "CLI 全命令与退出码速查",
    statBinValue: "4.2 MB + 11.3 MB",
    statBinLabel: "独立 h2t.exe CLI 与 Tauri 2 桌面 GUI 体积",
    statPlatformValue: "Win / Deck / macOS",
    statPlatformLabel: "跨平台 Rust 工作区 · 零 Node 运行时依赖",
    statPresetsValue: "3 套内置人格",
    statPresetsLabel: "零基础向导 · 老玩家联机向导 · 萌新小白",
    statGuardValue: "退出码 4 / 5",
    statGuardLabel: "真实存档硬隔离门禁 & 显式安装授权门禁",
    jump1: "开房与 Steam 邀请",
    jump2: "三套 AI 人格预设",
    jump3: "Antigravity 弹窗安装",
    jump4: "9 套礼服与描边",
    jump5: "开放声线包",
    jump6: "记忆库与 Debug",
    p1Tag: "01 · 严格 CLI-FIRST（D116）",
    p1Title: "GUI 按钮与 CLI 命令行 100% 等价",
    p1Body: "Tauri 2 界面里所有 20 个命令均薄委托至 `h2t-core`，与独立 `h2t.exe` 同源。任何操作均可加 `--dry-run --json` 预先审阅确定性启动参数。",
    p2Tag: "02 · 纯人类联机零额外依赖",
    p2Title: "Antigravity 仅在需要时弹窗询问",
    p2Body: "Steam 好友邀请、无头权威开房、9 套礼服与文字带宽语音均不依赖任何 AI CLI；只有点击 AI 队友或自修复功能且未检测到运行时，才会弹窗询问是否自动下载。",
    p3Tag: "03 · 真实存档进程级硬隔离",
    p3Title: "绝不触碰原版 Saved Games",
    p3Body: "所有启动器配置、声线包与长期记忆均落在独立目录；若 `--config-dir` 误指向原版 `Saved Games\\Hades II`，核心层直接以确定性退出码 4 拒绝执行。",
    guiPaneLabel: "桌面 GUI 界面（h2t-launcher.exe）",
    cliPaneLabel: "等价 CLI 命令（h2t.exe）",
    zoomHint: "点击查看大图",
    copyBtn: "复制命令",
    copiedBtn: "已复制",
    closeBtn: "关闭",

    w1Step: "功能 01 · 联机开房、Steam 好友邀请与无头开房（D108 / D111）",
    w1Title: "一键无头开房、生成 Steam 邀请链接与 URI 直连入房",
    w1Desc: "支持 Steam 好友邀请 / Valve SDR 中继、云端无头房间码与局域网 TCP 三模式。勾选 `-WithClient` 后会在后台拉起隐藏低显存无头权威，同时自动打开你的全画质前台客机；AI 队友客机默认低画质且静音（`/DisableAudio=true`），主播录屏时可随时勾选高画质与有声。",
    w1GuiSub: "页签 1：联机开房 / 入房",
    w1Alt: "Hades2Together 启动器联机开房与 Steam 好友邀请 GUI 截图",
    w1Note1: "勾选「同时启动本机玩家客机 (`-WithClient`)」，单套 Steam 账号即可一键当房主并直接游玩。",
    w1Note2: "日常开黑保持「主播高画质」与「AI 客机有声」不勾选，显著省显存且避免双份游戏音效重音。",
    w1Note3: "右侧直接粘贴好友发来的 `steam://joinlobby/1145350/...` 或 `h2t://join?...` 即可校验并生成入房计划。",
    w1Tip: "提示：若要录制高画质双屏/多屏展示视频，在 `h2t room host` 追加 `--ai-high-graphics --ai-audio` 即可。",

    w2Step: "功能 02 · 三套内置主打 AI 搭档人格预设（D116 / D117）",
    w2Title: "零基础向导 × 老玩家联机向导 × 萌新小白搭档",
    w2Desc: "开箱内置三套针对不同玩家画像打磨的人格预设，均无任何字库束缚，并支持一键导出 Markdown/JSON 自由改写或导入自定义人设。",
    w2GuiSub: "页签 2：AI 搭档与人格",
    w2Alt: "Hades2Together 启动器三套内置 AI 人格预设 GUI 截图",
    w2Note1: "guide-newcomer（零基础新手向导）：面向连《哈迪斯 2》都没玩过的玩家，从零科普血蓝、法阵、冲刺、键位、众神与 Boss 机制。",
    w2Note2: "guide-veteran（老玩家联机向导）：面向玩过《哈迪斯》但首次用 H2T 的玩家，跳过基础操作废话，直切跨图投票、独立钱包、80% 仇恨拉怪与跨席「源起」双诅咒配合。",
    w2Note3: "rookie（萌新小白搭档）：不注入世界观百科、偏近战平 A 爱发问，陪老玩家重温初见冥界的惊喜。",
    w2Tip: "提示：使用 `h2t agent presets export rookie --out ./my-rookie.md --format md` 可把内置预设导出来自由魔改。",

    w3Step: "功能 03 · Antigravity 按需检测与弹窗自动下载（D116）",
    w3Title: "绝不静默下载：仅在点击 Agent 功能且未安装时弹出三按钮确认框",
    w3Desc: "Antigravity 现已放开香港等地区限制，玩家无需再手动去官网找安装包。只有当你点击 AI 搭档或 Debug 自修复功能且本机未检测到 `antigravity`/`agy` 等可用运行时，启动器才会弹窗征求授权，确认后自动从官方渠道下载安装。",
    w3GuiSub: "按需弹窗：三按钮授权确认框",
    w3Alt: "Hades2Together 启动器 Antigravity 按需安装确认弹窗 GUI 截图",
    w3Note1: "纯人类联机（Steam 建房/入房、无头权威、9 套礼服）完全不会弹出此窗口，零额外依赖。",
    w3Note2: "明确提供三个选项：「自动下载安装 Antigravity」、「改用其他已安装 CLI / 手动配置」、「暂不安装」。",
    w3Note3: "若当前网络受限或校验异常，会自动优雅降级为给出官方下载链接，绝不卡死启动器。",
    w3Tip: "CLI 同款防静默门禁：未传 `--yes` 执行 `h2t agent runtime install --runtime antigravity` 时零网络请求，直接返回 `awaiting_confirmation` 与退出码 5。",

    w4Step: "功能 04 · D120 每席原版 9 套礼服贴图与角色描边",
    w4Title: "零额外美术资源，混战中一眼认清每位队友",
    w4Desc: "直接调用原版默认装与 8 套阿剌克涅丝绸礼服（`default`、`arachne_a`~`arachne_h`），叠加 8 种官方高辨识度描边色（或自定义 `#RRGGBB`）与脚底席位光环（`seatRing`），完美兼容全部武器动作。",
    w4GuiSub: "页签 3：礼服与描边外观",
    w4Alt: "Hades2Together 启动器 D120 9 套原版礼服与描边色 GUI 截图",
    w4Note1: "局内真实拾取阿剌克涅礼服祝福时，原版玩法礼服优先级保持不变。",
    w4Note2: "右侧直观展示 8 席默认外观与描边色循环表，超过 4 人也能清晰区分。",
    w4Note3: "可随时开关脚底席位光环 `seatRing`，只保留礼服贴图与角色描边。",
    w4Tip: "提示：CLI 支持直接传入十六进制描边色，例如 `--tint \"#C084FC\"`。",

    w5Step: "功能 05 · D114 文字带宽全员语音与开放声线包（h2t-voice-prompt-v1）",
    w5Title: "4 套官方声线包、播放策略切换与实时 JSON 校验",
    w5Desc: "哪怕 0 个 Agent 的纯人类开黑，默认也可走极低带宽文字语音流（本地 CPU ASR → 文字同步 → 本地 Qwen3-TTS / Kokoro / Edge 播报）。在启动器内可挑选 4 套官方声线、切换 `playbackMode`，或粘贴任意社区 `*.voice.json` 实时校验 Schema 与 SHA-256 `voiceHash`。",
    w5GuiSub: "页签 4：开放声线包 (D114)",
    w5Alt: "Hades2Together 启动器 D114 开放声线包与校验器 GUI 截图",
    w5Note1: "内置 4 套官方声线（阳光伙伴、冷静战术官、墨渊 · 慵懒向导、星光 · 元气猫娘），Rust 与 Python 端 `voiceHash` 逐字节一致。",
    w5Note2: "支持三种播放策略：`agents_only`（默认仅播 AI 搭档）、`everyone`（全员文字转声线）或 `off`。",
    w5Note3: "导入社区 `.voice.json` / `.zip` 严格拦截 Zip-Slip 路径穿越、符号链接、重复 JSON 键与非白名单可执行文件。",
    w5Tip: "提示：`h2t voice fetch` 会自动把 GitHub `blob` 页面链接改写为 `raw` 直链，通过 Schema 校验后才落盘。",

    w6Step: "功能 06 · D113 长期记忆库自托管 & D121 自修复 Debug-to-PR",
    w6Title: "Markdown 记忆备份 / Git PR 同步与隐私脱敏一键报障",
    w6Desc: "在一个面板里管理 AI 搭档跨局成长的 Markdown 长期记忆（Zip 导入导出与 Git PR 分支同步，绝不覆盖 `main`），并在联机遇到 Bug 时一键抓脱敏黑匣子排查。",
    w6GuiSub: "页签 5：记忆库与 Debug",
    w6Alt: "Hades2Together 启动器 D113 长期记忆库与 D121 自修复 Debug-to-PR GUI 截图",
    w6Note1: "记忆库 `push-pr` 永远推向独立分支供你审阅，绝不直接覆盖主干历史。",
    w6Note2: "普通玩家模式（`player`，默认）：抓包脱敏后先问是否花费 Token 尝试自修复；上传前展示脱敏预览；未登录 GitHub 时自动导出匿名 `.patch` 或诊断 `.zip` 供社群求助。",
    w6Note3: "开发者模式（`developer`）：日常手工测试中零询问自动隔离修复、跑回归门禁并提交 Draft PR。",
    w6Tip: "提示：所有桥接命令都支持 `--dry-run --json`，人类玩家和 Agent 都能先预览精确 Python 调用参数。",

    refEyebrow: "完整 UNIX CLI 契约速查",
    refTitle: "h2t 全量命令分组与确定性退出码",
    refIntro: "全套 38 组子命令均提供详尽帮助与可复制示例，在终端执行 `h2t --help` 或 `h2t <分组> <动作> --help` 即可查看。",
    thGroup: "命令分组",
    thSub: "主要子命令",
    thPurpose: "用途与关键说明",
    rEnv: "自动探测 Steam 版《哈迪斯 II》目录（libraryfolders.vdf / 注册表 / Steam Deck / macOS），支持 --game-dir 覆盖",
    rConfig: "查看、初始化并原子写入独立启动器配置（绝不写入原版 Saved Games）",
    rRoom: "生成无头权威 + 客机启动计划、生成 steam:// 与 h2t:// 邀请链接、校验解析入房 URI",
    rAgent: "查看/导出/导入三套内置人格预设、按需检测/安装 Agent 运行时（带授权门禁）、生成 AI 搭档启动计划",
    rApp: "查看并配置 D120 9 套原版礼服贴图、8 种官方描边色或自定义 #RRGGBB、脚底席位光环 seatRing",
    rVoice: "查看内置声线包、严格校验/安全导入或拉取社区 h2t-voice-prompt-v1 声线包、装备并切换 playbackMode",
    rMem: "桥接 D113 memory_workspace.py：查看工作区状态、Zip 导入导出、安全推送独立 Git PR 分支",
    rDbg: "桥接 D121 tools/debug_agent/cli.py：支持 player 授权/匿名离线包模式与 developer 自动 Draft PR 模式",
    ex0Title: "退出码 0 · 成功",
    ex0Desc: "执行成功（配合 --json 输出严格机器可读 JSON）。",
    ex2Title: "退出码 2 · 参数或 Schema 错误",
    ex2Desc: "CLI 参数不合法、邀请 URI 校验失败或声线包未通过 Schema 校验。",
    ex4Title: "退出码 4 · 存档硬隔离拦截",
    ex4Desc: "检测到配置目录误指原版 Saved Games\\Hades II，主动拒绝写入。",
    ex5Title: "退出码 5 · 等待用户明确授权",
    ex5Desc: "运行时下载安装或 Debug 上传未传 --yes，安全暂停等待玩家确认。",
    footer: "Hades2Together · GNU GPLv3 永久开源免费 · 《哈迪斯 II》非官方社区联机模组",
    sourceAction: "在 GitHub 查看源代码",
  },
};

const languageButtons = document.querySelectorAll("[data-language]");
const textNodes = document.querySelectorAll("[data-t]");
const altNodes = document.querySelectorAll("[data-alt-t]");
const lightbox = document.getElementById("shot-lightbox");
const lightboxImg = document.getElementById("shot-lightbox-img");
const lightboxTitle = document.getElementById("shot-lightbox-title");
const lightboxClose = document.getElementById("shot-lightbox-close");
const cliToggle = document.getElementById("toggle-show-cli");

function setShowCli(enabled) {
  const on = Boolean(enabled);
  document.body.classList.toggle("show-cli", on);
  if (cliToggle) cliToggle.checked = on;
}

if (cliToggle) {
  cliToggle.addEventListener("change", () => {
    setShowCli(cliToggle.checked);
  });
}

// Default to clean GUI-only view unless explicitly enabled via checkbox or ?cli=1
const initialShowCli = new URLSearchParams(location.search).get("cli") === "1";
setShowCli(initialShowCli);

let currentLang = getInitialLanguage();

function applyLanguage(lang) {
  currentLang = lang === "zh-CN" ? "zh-CN" : "en";
  const dict = copy[currentLang];
  document.documentElement.lang = currentLang;
  document.title = dict.pageTitle;

  for (const el of textNodes) {
    const key = el.dataset.t;
    if (key && dict[key]) el.textContent = dict[key];
  }
  for (const el of altNodes) {
    const key = el.dataset.altT;
    if (key && dict[key]) el.setAttribute("alt", dict[key]);
  }
  for (const btn of languageButtons) {
    btn.setAttribute("aria-pressed", String(btn.dataset.language === currentLang));
  }
  for (const btn of document.querySelectorAll(".copy-btn")) {
    if (!btn.classList.contains("copied")) {
      btn.textContent = dict.copyBtn;
    }
  }

  const hash = buildStateHash({ lang: currentLang });
  for (const id of ["brand-link", "nav-home-link", "back-link"]) {
    const link = document.getElementById(id);
    if (link) {
      link.setAttribute("href", `../${hash}`);
    }
  }
  const techLink = document.getElementById("nav-tech-link");
  if (techLink) techLink.setAttribute("href", `../tech/${hash}`);
  const milestonesLink = document.getElementById("nav-milestones-link");
  if (milestonesLink) milestonesLink.setAttribute("href", `../milestones/${hash}`);
  updateHeroDownload();
}

function detectUserOS() {
  const ua = String(navigator.userAgent || "");
  const plat = String(navigator.userAgentData?.platform || navigator.platform || "");
  const combined = `${plat} ${ua}`.toLowerCase();
  if (/steamdeck|steamos|valve/i.test(combined)) return { id: "steamdeck", label: "Steam Deck" };
  if (/win/i.test(plat) || /windows/i.test(ua)) return { id: "windows", label: "Windows" };
  if (/mac/i.test(plat) || /macintosh|mac os x/i.test(ua)) return { id: "macos", label: "macOS" };
  if (/linux|x11/i.test(combined) && !/android/i.test(combined)) return { id: "linux", label: "Linux" };
  return { id: "unknown", label: "Windows" };
}

const userOS = detectUserOS();
let latestRelease = null;
function updateHeroDownload() {
  const dl = document.getElementById("hero-download-link");
  if (!dl) return;
  const dict = copy[currentLang];
  if (latestRelease && latestRelease.url) {
    dl.setAttribute("href", latestRelease.url);
    dl.removeAttribute("target");
    dl.removeAttribute("rel");
    const tpl = latestRelease.nativeForOS ? dict.heroDownloadReady : dict.heroDownloadFallback;
    dl.textContent = tpl.replace("{os}", userOS.label).replace("{tag}", latestRelease.tag);
  } else {
    dl.setAttribute("href", "https://github.com/MuGdxy/Hades2Together/releases");
    dl.setAttribute("target", "_blank");
    dl.setAttribute("rel", "noopener noreferrer");
    dl.textContent = dict.heroDownloadCta.replace("{os}", userOS.label);
  }
}

async function resolveLatestRelease() {
  const assetPath = "/MuGdxy/Hades2Together/releases/download/";
  const modPattern = /^Hades2Together-(?:Launcher|Mod)-[0-9A-Za-z._-]+\.zip$/;
  const linuxPattern = /^Hades2Together-[0-9A-Za-z._-]*(?:linux|steamos|deck)[0-9A-Za-z._-]*\.(?:tar\.gz|AppImage|zip)$/i;
  const macPattern = /^Hades2Together-[0-9A-Za-z._-]*(?:mac|darwin|osx)[0-9A-Za-z._-]*\.(?:dmg|tar\.gz|zip)$/i;
  try {
    const res = await fetch("https://api.github.com/repos/MuGdxy/Hades2Together/releases?per_page=20", {
      headers: { Accept: "application/vnd.github+json" },
      signal: AbortSignal.timeout(8000),
    });
    if (!res.ok) return;
    const releases = await res.json();
    if (!Array.isArray(releases)) return;
    for (const rel of releases) {
      if (rel?.draft !== false || !rel.tag_name) continue;
      let winExe = null, winZip = null, linuxAsset = null, macAsset = null;
      for (const a of rel.assets ?? []) {
        if (a?.state !== "uploaded" || typeof a?.name !== "string") continue;
        let href = "";
        try {
          const u = new URL(a.browser_download_url);
          if (u.origin === "https://github.com" && u.pathname.startsWith(assetPath) && u.pathname.endsWith(`/${a.name}`)) {
            href = u.href;
          }
        } catch {
          continue;
        }
        if (!href) continue;
        if (a.name === "Hades2Together-Setup.exe") winExe = href;
        else if (linuxPattern.test(a.name) && !linuxAsset) linuxAsset = href;
        else if (macPattern.test(a.name) && !macAsset) macAsset = href;
        else if (modPattern.test(a.name) && !winZip) winZip = href;
      }
      const winPick = winExe || winZip;
      if ((userOS.id === "steamdeck" || userOS.id === "linux") && linuxAsset) {
        latestRelease = { tag: rel.tag_name, url: linuxAsset, nativeForOS: true };
        updateHeroDownload(); return;
      }
      if (userOS.id === "macos" && macAsset) {
        latestRelease = { tag: rel.tag_name, url: macAsset, nativeForOS: true };
        updateHeroDownload(); return;
      }
      if (winPick) {
        const nativeForOS = userOS.id === "windows" || userOS.id === "unknown";
        latestRelease = { tag: rel.tag_name, url: winPick, nativeForOS };
        updateHeroDownload(); return;
      }
    }
  } catch {
    // offline fallback keeps GitHub Releases link
  }
}

for (const btn of languageButtons) {
  btn.addEventListener("click", () => {
    const next = btn.dataset.language;
    saveLanguage(next);
    applyLanguage(next);
  });
}

// Copy buttons for CLI blocks
for (const btn of document.querySelectorAll(".copy-btn")) {
  btn.addEventListener("click", async () => {
    const box = btn.closest(".cli-box");
    const pre = box ? box.querySelector("pre") : null;
    if (!pre) return;
    const text = pre.textContent.trim();
    try {
      await navigator.clipboard.writeText(text);
    } catch {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      document.execCommand("copy");
      ta.remove();
    }
    const dict = copy[currentLang];
    btn.textContent = dict.copiedBtn;
    btn.classList.add("copied");
    setTimeout(() => {
      btn.classList.remove("copied");
      btn.textContent = copy[currentLang].copyBtn;
    }, 1800);
  });
}

// Screenshot lightbox zoom
for (const figure of document.querySelectorAll(".shot-frame")) {
  figure.addEventListener("click", () => {
    const img = figure.querySelector("img");
    if (!img || !lightbox || !lightboxImg) return;
    lightboxImg.src = img.getAttribute("src") || "";
    lightboxImg.alt = img.getAttribute("alt") || "";
    if (lightboxTitle) lightboxTitle.textContent = img.getAttribute("alt") || "";
    lightbox.showModal();
  });
}

if (lightboxClose && lightbox) {
  lightboxClose.addEventListener("click", () => lightbox.close());
  lightbox.addEventListener("click", (ev) => {
    if (ev.target === lightbox) lightbox.close();
  });
}

applyLanguage(currentLang);
resolveLatestRelease();
