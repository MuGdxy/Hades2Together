import { buildStateHash, getInitialLanguage, saveLanguage } from "../assets/spoilers.js";

const copy = {
  en: {
    pageTitle: "Launcher Guide | Hades2Together",
    skip: "Skip to content",
    navHome: "Downloads",
    navWorkflows: "Guide",
    navCliRef: "CLI Reference",
    navTech: "Tech",
    navMilestones: "Live Proof",
    back: "Back to downloads",
    heroEyebrow: "HADES2TOGETHER LAUNCHER",
    heroTitle: "Launcher Guide",
    heroDesc: "Everything you need to host Steam co-op, pick an AI companion personality, switch dresses and outlines, or pick a voice pack—all in one desktop app.",
    toggleCliLabel: "Show CLI commands (advanced / developers)",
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
    jump5: "Voice Packs",
    jump6: "Memories & Feedback",
    p1Tag: "01 · STRICT CLI-FIRST (D116)",
    p1Title: "100% Parity Between GUI & CLI",
    p1Body: "Every action in the Tauri 2 UI delegates directly to h2t-core—the same core compiled into h2t.exe. Append --dry-run --json to preview exact process launch arguments before running anything.",
    p2Tag: "02 · PURE HUMAN CO-OP ZERO BLOAT",
    p2Title: "AI Runtime Only Asked On Demand",
    p2Body: "Steam invites, headless background hosting, 9 retail costumes, and text-bandwidth voice work without any AI CLI installed. Antigravity download is only prompted if you click an Agent feature.",
    p3Tag: "03 · SAVED GAMES HARD GUARD",
    p3Title: "Real Saves Never Touched",
    p3Body: "All launcher configs, voice packs, and Agent memories live in an isolated user folder. Pointing --config-dir at Saved Games\\Hades II is refused deterministically with exit code 4.",
    guiPaneLabel: "Launcher Window",
    cliPaneLabel: "CLI Command",
    zoomHint: "Click to zoom",
    copyBtn: "Copy",
    copiedBtn: "Copied",
    closeBtn: "Close",

    w1Step: "01 · CO-OP & INVITES",
    w1Title: "Host a Room or Join a Friend",
    w1Desc: "Play over Steam Friends, a cloud room code, or LAN. Check \"Launch local game client\" to host and play from one PC with a single Steam account. AI teammate windows default to low-VRAM silent mode so they don't slow down your game.",
    w1GuiSub: "Tab 1: Host & Join",
    w1Alt: "Hades2Together Launcher Host and Join screenshot",
    w1Note1: "Pick Steam Friends, Cloud Room Code, or LAN, then click Host to start.",
    w1Note2: "Keep AI high graphics & AI audio off for smoother performance; turn them on anytime if you want split-screen recording.",
    w1Note3: "Paste a friend's invite link on the right to jump straight into their room.",
    w1Tip: "Tip: Add --ai-high-graphics --ai-audio when recording side-by-side showcase footage.",

    w2Step: "02 · AI COMPANION PERSONALITIES",
    w2Title: "Three Ready-to-Play AI Teammates",
    w2Desc: "Pick the companion style that fits your play session—or import and edit your own custom personality anytime.",
    w2GuiSub: "Tab 2: AI Companions",
    w2Alt: "Hades2Together Launcher AI Companion presets screenshot",
    w2Note1: "Newcomer Guide: For players new to Hades II—explains basics, boons, gods, and bosses as you play together.",
    w2Note2: "Co-op Guide: For Hades veterans new to co-op—skips basic tutorials and focuses on team votes, shared purchases, and duo builds.",
    w2Note3: "Curious Rookie: Plays beside you with fresh eyes and zero spoilers, letting experienced players guide a lively teammate.",
    w2Tip: "Tip: Export any preset via `h2t agent presets export <id> --format md` to customize it.",

    w3Step: "03 · ON-DEMAND AI SETUP",
    w3Title: "Optional Auto-Install When Using AI Teammates",
    w3Desc: "Playing co-op with human friends needs zero extra tools. Only when you enable AI features without Antigravity installed will the launcher ask if you'd like it downloaded and installed automatically.",
    w3GuiSub: "Confirmation Prompt",
    w3Alt: "Hades2Together Launcher Antigravity install prompt screenshot",
    w3Note1: "Co-op with human friends never triggers this prompt.",
    w3Note2: "Choose auto-install, point to another tool you already use, or skip for now—nothing is ever downloaded silently.",
    w3Note3: "If your network blocks automatic download, the launcher provides the official download page instead of hanging.",
    w3Tip: "CLI safety: running `h2t agent runtime install --runtime antigravity` without `--yes` exits with code 5 and never downloads silently.",

    w4Step: "04 · COSTUMES & OUTLINES",
    w4Title: "9 Dresses & Per-Player Outlines",
    w4Desc: "Tell teammates apart effortlessly during chaotic fights using Melinoe's 9 built-in dresses, custom outline colors, and an optional under-foot ring.",
    w4GuiSub: "Tab 3: Appearance",
    w4Alt: "Hades2Together Launcher Costumes and Outlines screenshot",
    w4Note1: "Choose from the default look plus 8 Arachne dresses without affecting in-run Arachne boons or weapon animations.",
    w4Note2: "Pick any of the 8 preset outline colors or enter your own hex color.",
    w4Note3: "Toggle the under-foot ring on or off anytime.",
    w4Tip: "Tip: Pass `--tint \"#C084FC\"` to set a custom hex outline color from the CLI.",

    w5Step: "05 · TEAMMATE VOICES",
    w5Title: "Built-in & Community Voice Packs",
    w5Desc: "Choose from 4 built-in voice styles or import community-shared voice packs, and decide whether to hear AI teammates, everyone, or keep voice playback off.",
    w5GuiSub: "Tab 4: Voice Packs",
    w5Alt: "Hades2Together Launcher Voice Packs screenshot",
    w5Note1: "Includes 4 official voices ready to equip right away.",
    w5Note2: "Switch playback between AI teammates only, everyone, or off.",
    w5Note3: "Paste or import community voice pack files with automatic safety checks.",
    w5Tip: "Tip: `h2t voice fetch` accepts GitHub links directly and validates packs before saving.",

    w6Step: "06 · MEMORIES & BUG REPORTS",
    w6Title: "Back Up Companion Memories & Report Issues",
    w6Desc: "Back up or move your AI teammate's memories between PCs, and gather privacy-scrubbed bug reports in one click if something goes wrong.",
    w6GuiSub: "Tab 5: Memories & Feedback",
    w6Alt: "Hades2Together Launcher Memories and Bug Report screenshot",
    w6Note1: "Export or import companion memories as a single zip file, or sync them to your own backup branch.",
    w6Note2: "Bug reporting strips personal paths and tokens automatically and always asks for your preview approval before uploading.",
    w6Note3: "No GitHub account? Export an offline report bundle to share in community channels.",
    w6Tip: "Tip: Append `--dry-run --json` to preview exact arguments before running bridge commands.",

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
    rUpd: "Check GitHub Releases for newer launcher builds and stage/apply atomic rollback-safe self-updates (--yes consent gate)",
    ex0Title: "Exit 0 · OK",
    ex0Desc: "Command succeeded (valid JSON emitted with --json).",
    ex2Title: "Exit 2 · Usage / Schema",
    ex2Desc: "Invalid CLI flags, URI syntax, or h2t-voice-prompt-v1 validation error.",
    ex4Title: "Exit 4 · Saved Games Guard",
    ex4Desc: "Refused path pointing inside real Saved Games\\Hades II.",
    ex5Title: "Exit 5 · Consent Required",
    ex5Desc: "Runtime install or debug upload paused awaiting explicit --yes confirmation.",
    footer: "Hades2Together · GNU GPLv3 Free & Open Source Forever · Unofficial community mod for Hades II",
    kookAction: "Join KOOK Community",
    sourceAction: "Source on GitHub",
  },
  "zh-CN": {
    pageTitle: "启动器使用指南｜Hades2Together",
    skip: "跳到主要内容",
    navHome: "返回下载页",
    navWorkflows: "使用指南",
    navCliRef: "CLI 命令速查",
    navTech: "技术分享",
    navMilestones: "全流程实机",
    back: "返回下载页",
    heroEyebrow: "HADES2TOGETHER 启动器",
    heroTitle: "启动器使用指南",
    heroDesc: "打开桌面启动器即可一键邀请好友开黑、选择 AI 搭档性格、更换礼服与声线，无需接触任何命令行。",
    toggleCliLabel: "显示命令行（高级用户 / 开发者）",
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
    jump5: "切换声线",
    jump6: "记忆备份与反馈",
    p1Tag: "01 · 严格 CLI-FIRST（D116）",
    p1Title: "GUI 按钮与 CLI 命令行 100% 等价",
    p1Body: "Tauri 2 界面里所有 20 个命令均薄委托至 `h2t-core`，与独立 `h2t.exe` 同源。任何操作均可加 `--dry-run --json` 预先审阅确定性启动参数。",
    p2Tag: "02 · 纯人类联机零额外依赖",
    p2Title: "Antigravity 仅在需要时弹窗询问",
    p2Body: "Steam 好友邀请、无头权威开房、9 套礼服与文字带宽语音均不依赖任何 AI CLI；只有点击 AI 队友或自修复功能且未检测到运行时，才会弹窗询问是否自动下载。",
    p3Tag: "03 · 真实存档进程级硬隔离",
    p3Title: "绝不触碰原版 Saved Games",
    p3Body: "所有启动器配置、声线包与长期记忆均落在独立目录；若 `--config-dir` 误指向原版 `Saved Games\\Hades II`，核心层直接以确定性退出码 4 拒绝执行。",
    guiPaneLabel: "启动器界面",
    cliPaneLabel: "CLI 命令",
    zoomHint: "点击查看大图",
    copyBtn: "复制命令",
    copiedBtn: "已复制",
    closeBtn: "关闭",

    w1Step: "01 · 联机开房与邀请好友",
    w1Title: "一键开房或粘贴链接加入好友",
    w1Desc: "支持 Steam 好友邀请、云端房间码和局域网直连。勾选「同时启动本机玩家客机」即可单台电脑、单套 Steam 账号直接开房并开始游戏；AI 队友窗口默认省显存静音运行，录屏时可随时切回高画质与声音。",
    w1GuiSub: "联机开房 / 入房",
    w1Alt: "Hades2Together 启动器联机开房与加入界面截图",
    w1Note1: "选择 Steam 好友、云端房间码或局域网后，点击按钮即可开房。",
    w1Note2: "日常游玩保持 AI 高画质与声音关闭，更省显卡且不重音；需要录屏展示时再勾选。",
    w1Note3: "右侧直接粘贴好友发来的邀请链接，一键加入房间。",
    w1Tip: "提示：录制高画质多屏展示时，可追加 `--ai-high-graphics --ai-audio`。",

    w2Step: "02 · 选择 AI 搭档性格",
    w2Title: "三套开箱即用的搭档性格",
    w2Desc: "按你的游玩习惯挑选现成的 AI 搭档性格，也随时支持导出修改或导入自定义设定。",
    w2GuiSub: "AI 搭档与人格",
    w2Alt: "Hades2Together 启动器 AI 搭档性格选择界面截图",
    w2Note1: "零基础新手向导：适合没玩过《哈迪斯 II》的玩家，边打边科普基础操作、祝福、众神与 Boss 打法。",
    w2Note2: "老玩家联机向导：适合熟悉《哈迪斯》的玩家，跳过基础教学，直接配合联机过门投票、资源协作与双人构筑。",
    w2Note3: "萌新小白搭档：充满好奇心与探索欲，陪老玩家重温初见冥界的乐趣。",
    w2Tip: "提示：可用 `h2t agent presets export rookie --out ./my-rookie.md --format md` 导出自定义修改。",

    w3Step: "03 · 按需安装 AI 组件",
    w3Title: "仅在使用 AI 队友时弹窗询问安装",
    w3Desc: "纯好友联机无需安装任何额外组件。只有当你启用 AI 队友且电脑尚未安装 Antigravity 时，启动器才会弹窗询问是否自动帮你下载安装，绝不私自下载。",
    w3GuiSub: "安装确认弹窗",
    w3Alt: "Hades2Together 启动器按需安装确认弹窗截图",
    w3Note1: "和好友联机时不会弹出此提示，零额外依赖。",
    w3Note2: "弹窗提供三个明确选项：自动下载安装、改用你已安装的其他工具，或暂不安装。",
    w3Note3: "如遇网络受限，会自动给出官方下载页链接，不会卡住启动器。",
    w3Tip: "提示：命令行未传 `--yes` 时不会发起网络下载，安全返回退出码 5。",

    w4Step: "04 · 更换礼服与描边颜色",
    w4Title: "9 套原版礼服与专属描边，混战不认错人",
    w4Desc: "自由选择默认装或 8 套阿剌克涅礼服，搭配不同描边颜色和脚底席位光环，多人混战一眼找到队友。",
    w4GuiSub: "礼服与描边外观",
    w4Alt: "Hades2Together 启动器礼服与描边选择界面截图",
    w4Note1: "局内拾取真实阿剌克涅礼服祝福时，原版效果不受影响。",
    w4Note2: "右侧可直观预览多位玩家的默认礼服与描边色搭配。",
    w4Note3: "脚底席位光环可随时按个人喜好开关。",
    w4Tip: "提示：命令行支持自定义十六进制颜色，例如 `--tint \"#C084FC\"`。",

    w5Step: "05 · 切换队友声线",
    w5Title: "4 套官方声线与社区声线包",
    w5Desc: "内置 4 套风格各异的官方声线，也可导入社区分享的声线包文件；支持自由选择仅播报 AI 队友、全员播报或关闭语音。",
    w5GuiSub: "声线包管理",
    w5Alt: "Hades2Together 启动器声线包界面截图",
    w5Note1: "内置阳光伙伴、冷静战术官、墨渊、星光 4 套声线，点击即可切换。",
    w5Note2: "可在「仅播报 AI 搭档」「全员播报」「关闭」三种模式间自由切换。",
    w5Note3: "支持导入社区声线包文件，导入前会自动完成安全校验。",
    w5Tip: "提示：`h2t voice fetch` 支持直接粘贴 GitHub 链接拉取并校验声线包。",

    w6Step: "06 · 记忆备份与一键反馈问题",
    w6Title: "备份搭档记忆 & 遇异常一键求助",
    w6Desc: "随时将 AI 搭档的历局记忆打包备份或迁移到新电脑；游玩中遇到异常时，可一键整理已自动脱敏的诊断信息协助排查。",
    w6GuiSub: "记忆库与问题反馈",
    w6Alt: "Hades2Together 启动器记忆备份与问题反馈界面截图",
    w6Note1: "支持将搭档记忆导出为压缩包备份，或同步到你自己的云端仓库。",
    w6Note2: "反馈问题时会自动隐去本机路径等隐私信息，上传前一定会先展示内容并征求你的同意。",
    w6Note3: "没有 GitHub 账号也可直接导出离线反馈包，发到社群求助。",
    w6Tip: "提示：所有桥接命令均可加 `--dry-run --json` 预览调用参数。",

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
    rUpd: "查询官方 GitHub Releases 新版本并安全下载、SHA-256 校验、原子替换自动更新启动器（支持 --yes 授权门禁）",
    ex0Title: "退出码 0 · 成功",
    ex0Desc: "执行成功（配合 --json 输出严格机器可读 JSON）。",
    ex2Title: "退出码 2 · 参数或 Schema 错误",
    ex2Desc: "CLI 参数不合法、邀请 URI 校验失败或声线包未通过 Schema 校验。",
    ex4Title: "退出码 4 · 存档硬隔离拦截",
    ex4Desc: "检测到配置目录误指原版 Saved Games\\Hades II，主动拒绝写入。",
    ex5Title: "退出码 5 · 等待用户明确授权",
    ex5Desc: "运行时下载安装或 Debug 上传未传 --yes，安全暂停等待玩家确认。",
    footer: "Hades2Together · GNU GPLv3 永久开源免费 · 《哈迪斯 II》非官方社区联机模组",
    kookAction: "加入 KOOK 社群",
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
  for (const img of document.querySelectorAll("img[data-shot]")) {
    const fname = img.getAttribute("data-shot");
    if (fname) img.setAttribute("src", `./screenshots/${currentLang}/${fname}`);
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
