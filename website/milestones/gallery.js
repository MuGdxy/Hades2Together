import {
  acceptSpoilers,
  buildStateHash,
  getInitialLanguage,
  getRequestedChapter,
  getRequestedTier,
  hasSpoilerConsent,
  saveLanguage,
} from "../assets/spoilers.js";

const copy = {
  en: {
    skip: "Skip to content",
    back: "Back to downloads",
    navTech: "Tech",
    cancel: "Return to downloads",
    gateEyebrow: "SPOILER-GATED GALLERY",
    warning: "Story spoilers ahead",
    warningDetail: "This gallery contains live screenshots and three-window OBS recordings covering the entire Hades II campaign (S0–S11), co-op exclusive edges (X1–X5), and D093 speech/cutscene sync. Chapters are grouped by spoiler tier inside.",
    gateTierOpening: "Prologue & Underworld (S0–S2)",
    gateTierSurface: "Surface & Olympus (S3–S5)",
    gateTierEndgame: "Major Spoilers: Finale, Flashback, Credits & Epilogue (S6–S11)",
    gateTierCoop: "Co-op Edges & D093 AV Sync Showcase (X1–X5, Speech, Cutscene)",
    accept: "I understand, show milestones",
    collectionEyebrow: "M0 FULL-FLOW LIVE ACCEPTANCE · 105/105 PASS",
    title: "M0 Story Milestones",
    loading: "Loading the M0 milestone catalog…",
    failed: "The milestone catalog could not be loaded.",
    retry: "Retry",
    close: "Close",
    count: (chapters, photos, videos, edges) =>
      `${chapters} chapters · ${edges} M0 edges PASS · ${photos} live screenshots · ${videos} three-window videos`,
    recording: "Recorded in OBS across 3 live game windows (Authority + Guest 1 + Guest 2) with viewGuard +0/+0 and zero changes to real Saved Games.",
    release: "GitHub Releases",
    allTiers: "All chapters",
    before: "Before",
    action: "Action",
    after: "Result",
    highlights: "Three-window readback highlights",
    photo: "Open full screenshot",
    video: "Open / download MP4",
    releaseAssetPrefix: "Release asset:",
    zoom: "Enlarge screenshot",
    chapters: "Milestones directory",
    footer: "Hades2Together · M0 Live Verification Gallery",
    sourceAction: "Source on GitHub",
    formatDuration: (sec) => {
      const total = Math.round(sec);
      const mins = Math.floor(total / 60);
      const rem = total % 60;
      return mins > 0 ? `${mins}m ${String(rem).padStart(2, "0")}s` : `${rem}s`;
    },
  },
  "zh-CN": {
    skip: "跳到主要内容",
    back: "返回下载页",
    navTech: "技术分享",
    cancel: "返回下载页",
    gateEyebrow: "分级防剧透门禁",
    warning: "查看前请确认剧透",
    warningDetail: "本图集收录覆盖《哈迪斯 II》全流程（S0–S11）、多人专属边（X1–X5）及 D093 语音字幕与过场同步的实机关键帧截图与三窗 OBS 录像。进入后可按剧透等级分区浏览。",
    gateTierOpening: "序章与冥界初程（S0–S2）",
    gateTierSurface: "地表解封与奥林匹斯（S3–S5）",
    gateTierEndgame: "高能剧透：终局、回忆、片尾与尾声（S6–S11）",
    gateTierCoop: "多人专属机制与视听同步专场（X1–X5、语音字幕、过场屏障）",
    accept: "我已知晓，进入图集",
    collectionEyebrow: "M0 全流程三端实机验收 · 105/105 全通过",
    title: "M0 剧情里程碑",
    loading: "正在读取 M0 里程碑图集…",
    failed: "未能读取里程碑索引。",
    retry: "重试",
    close: "关闭",
    count: (chapters, photos, videos, edges) =>
      `${chapters} 个实机章节 · ${edges} 条 M0 边全通过 · ${photos} 张实机截图 · ${videos} 支三窗录像`,
    recording: "全部由 OBS 实机录制三窗口画面（权威端 + 席 1 + 席 2），全程 viewGuard +0/+0、真实 Saved Games 零改动。",
    release: "GitHub 发布页",
    allTiers: "全部章节",
    before: "前置状态",
    action: "实机操作",
    after: "验证结果",
    highlights: "三端读回亮点",
    photo: "查看高清截图",
    video: "打开 / 下载 MP4",
    releaseAssetPrefix: "发版文件名：",
    zoom: "放大截图",
    chapters: "里程碑目录",
    footer: "Hades2Together · M0 全流程实机展示页",
    sourceAction: "在 GitHub 查看源代码",
    formatDuration: (sec) => {
      const total = Math.round(sec);
      const mins = Math.floor(total / 60);
      const rem = total % 60;
      return mins > 0 ? `${mins} 分 ${String(rem).padStart(2, "0")} 秒` : `${rem} 秒`;
    },
  },
};

const $ = (id) => document.getElementById(id);
let language = getInitialLanguage();
let activeTier = getRequestedTier() || "all";
let pendingChapter = getRequestedChapter();
let catalog;
let approved = false;
let loading = false;

const lightbox = $("lightbox");

function el(tag, text, className) {
  const node = document.createElement(tag);
  if (text !== undefined && text !== "") node.textContent = text;
  if (className) node.className = className;
  return node;
}

function sitePeerPrefix() {
  const m = /^((?:\/n\/[A-Za-z0-9_.-]+)+)\/site\//.exec(location.pathname || "");
  return m ? m[1] : "";
}

function safeMediaUrl(value) {
  if (typeof value !== "string" || !value.trim()) return "";
  const trimmed = value.trim();
  if (trimmed.startsWith("./") || trimmed.startsWith("../")) {
    return trimmed;
  }
  if (trimmed.startsWith("/site/")) {
    return `${sitePeerPrefix()}${trimmed}`;
  }
  try {
    const url = new URL(trimmed);
    if (url.protocol === "https:" && url.origin === "https://github.com") {
      return url.href;
    }
  } catch {
    // Reject unsafe or malformed URLs.
  }
  return "";
}

function localized(value) {
  if (value && typeof value === "object") {
    return value[language] ?? value.en ?? value["zh-CN"] ?? "";
  }
  return String(value ?? "");
}

function updateCrossPageLinks() {
  const hash = buildStateHash({ lang: language });
  const backHref = `../${hash}`;
  for (const id of ["brand-link", "nav-back-link", "back-link", "cancel-link"]) {
    const node = $(id);
    if (node) node.href = backHref;
  }
  const techNav = $("nav-tech-link");
  if (techNav) techNav.href = `../tech/${hash}`;
}

function showPhoto(url, caption, meta) {
  const image = el("img");
  image.alt = caption;
  image.src = url;
  $("lightbox-image").replaceChildren(image);
  $("lightbox-caption").textContent = caption;
  $("lightbox-meta").textContent = meta || "";
  lightbox.showModal();
}

function renderPhotoFigure(item, chapterLabel) {
  const url = safeMediaUrl(item.src);
  if (!url) return null;
  const strings = copy[language];
  const capText = localized(item.caption);
  const originText = localized(item.origin);

  const figure = el("figure");
  const button = el("button", "", "photo-button");
  button.type = "button";
  button.setAttribute("aria-label", `${strings.zoom} · ${capText}`);
  const img = el("img", "", "media-visual");
  img.loading = "lazy";
  img.decoding = "async";
  img.alt = capText;
  img.src = url;
  button.append(img);
  button.addEventListener("click", () => showPhoto(url, capText, chapterLabel));
  figure.append(button);

  const caption = el("figcaption", capText);
  if (originText) caption.append(el("span", originText, "media-origin"));
  figure.append(caption);

  const metaRow = el("div", "", "media-meta-row");
  const openLink = el("a", strings.photo, "media-download");
  openLink.href = url;
  openLink.target = "_blank";
  openLink.rel = "noopener noreferrer";
  metaRow.append(openLink);
  figure.append(metaRow);

  return figure;
}

function renderVideoFigure(item) {
  const url = safeMediaUrl(item.videoUrl);
  if (!url) return null;
  const strings = copy[language];
  const capText = localized(item.caption);
  const originText = localized(item.origin);
  const posterUrl = safeMediaUrl(item.poster);

  const figure = el("figure");
  const video = el("video", "", "media-visual");
  video.controls = true;
  video.playsInline = true;
  video.setAttribute("playsinline", "");
  video.setAttribute("webkit-playsinline", "");
  video.preload = "none";
  if (posterUrl) video.poster = posterUrl;
  video.setAttribute("aria-label", capText);
  const source = el("source");
  source.src = url;
  source.type = "video/mp4";
  video.append(source);
  figure.append(video);

  const caption = el("figcaption", capText);
  if (originText) caption.append(el("span", originText, "media-origin"));
  figure.append(caption);

  const metaRow = el("div", "", "media-meta-row");
  const dlLink = el("a", strings.video, "media-download");
  dlLink.href = url;
  dlLink.target = "_blank";
  dlLink.rel = "noopener noreferrer";
  metaRow.append(dlLink);

  if (item.releaseAsset) {
    metaRow.append(el("span", `${strings.releaseAssetPrefix} ${item.releaseAsset}`, "media-asset-tag"));
  }
  figure.append(metaRow);

  return figure;
}

function renderChapter(chapter, tierMap) {
  const strings = copy[language];
  const loc = chapter[language] || chapter.en;
  const tierInfo = tierMap.get(chapter.tier);

  const section = el("article", "", "chapter");
  section.id = chapter.id;

  const top = el("div", "", "chapter-top");
  top.append(el("span", chapter.code, "chip chip-code"));
  if (chapter.badge) top.append(el("span", chapter.badge, "chip chip-pass"));
  if (tierInfo) {
    const tierChip = el("span", "", `chip chip-tier tier-${chapter.tier}`);
    tierChip.append(el("span", "", "tier-dot"), el("span", localized(tierInfo.shortLabel)));
    top.append(tierChip);
  }
  if (typeof chapter.durationSec === "number") {
    top.append(el("span", strings.formatDuration(chapter.durationSec), "chip chip-duration"));
  }
  section.append(top);

  section.append(el("h3", loc.title));
  if (loc.summary) section.append(el("p", loc.summary, "chapter-summary"));

  const details = el("div", "", "chapter-details");
  const facts = el("dl");
  for (const key of ["before", "action", "after"]) {
    const pair = el("div");
    pair.append(el("dt", strings[key]), el("dd", loc[key]));
    facts.append(pair);
  }
  details.append(facts);

  if (Array.isArray(loc.highlights) && loc.highlights.length) {
    const hlBox = el("div", "", "chapter-highlights");
    hlBox.append(el("h4", strings.highlights));
    const list = el("ul");
    for (const point of loc.highlights) list.append(el("li", point));
    hlBox.append(list);
    details.append(hlBox);
  }
  section.append(details);

  const mediaLayout = el("div", "", "media-layout");
  const videoWrap = el("div", "", "media-video-wrap");
  const photosWrap = el("div", "", "media-photos");
  const chapterLabel = `${chapter.code} · ${loc.title}`;

  for (const entry of chapter.media ?? []) {
    if (entry.kind === "video") {
      const fig = renderVideoFigure(entry);
      if (fig) videoWrap.append(fig);
    } else if (entry.kind === "photo") {
      const fig = renderPhotoFigure(entry, chapterLabel);
      if (fig) photosWrap.append(fig);
    }
  }

  if (videoWrap.childElementCount) mediaLayout.append(videoWrap);
  if (photosWrap.childElementCount) mediaLayout.append(photosWrap);
  section.append(mediaLayout);

  return section;
}

function renderCatalog() {
  const strings = copy[language];
  const tierList = Array.isArray(catalog.tiers) ? catalog.tiers : [];
  const tierMap = new Map(tierList.map((t) => [t.id, t]));
  const validTierIds = new Set(tierList.map((t) => t.id));
  if (activeTier !== "all" && !validTierIds.has(activeTier)) activeTier = "all";

  const totalPhotos = catalog.chapters.reduce(
    (sum, ch) => sum + (ch.media ?? []).filter((m) => m.kind === "photo").length,
    0,
  );
  const totalVideos = catalog.chapters.reduce(
    (sum, ch) => sum + (ch.media ?? []).filter((m) => m.kind === "video").length,
    0,
  );
  const edgesLabel = `${catalog.summary?.edgesPassed ?? 105}/${catalog.summary?.edgesTotal ?? 105}`;
  $("summary").textContent = strings.count(catalog.chapters.length, totalPhotos, totalVideos, edgesLabel);

  const links = $("collection-links");
  links.replaceChildren();
  const relUrl = safeMediaUrl(catalog.releaseBaseUrl);
  if (relUrl) {
    const a = el("a", strings.release, "button button-secondary");
    a.href = relUrl;
    a.target = "_blank";
    a.rel = "noopener noreferrer";
    links.append(a);
  }

  const filterBar = $("tier-filters");
  filterBar.replaceChildren();
  const allBtn = el("button", `${strings.allTiers} (${catalog.chapters.length})`, "tier-filter-btn");
  allBtn.type = "button";
  allBtn.setAttribute("aria-pressed", String(activeTier === "all"));
  allBtn.addEventListener("click", () => {
    activeTier = "all";
    renderCatalog();
  });
  filterBar.append(allBtn);

  for (const tier of tierList) {
    const count = catalog.chapters.filter((ch) => ch.tier === tier.id).length;
    const btn = el("button", "", `tier-filter-btn tier-${tier.id}`);
    btn.type = "button";
    btn.setAttribute("aria-pressed", String(activeTier === tier.id));
    btn.append(el("span", "", "tier-dot"), el("span", `${localized(tier.label)} (${count})`));
    btn.addEventListener("click", () => {
      activeTier = tier.id;
      renderCatalog();
    });
    filterBar.append(btn);
  }

  const visibleChapters = activeTier === "all"
    ? catalog.chapters
    : catalog.chapters.filter((ch) => ch.tier === activeTier);

  const nav = $("chapter-list");
  nav.replaceChildren();
  for (const ch of visibleChapters) {
    const loc = ch[language] || ch.en;
    const jump = el("a", "", "chapter-jump");
    jump.href = `#${encodeURIComponent(ch.id)}`;
    jump.append(el("span", ch.code, "chapter-jump-code"), el("span", loc.title));
    jump.addEventListener("click", (event) => {
      event.preventDefault();
      $(ch.id)?.scrollIntoView({ behavior: "smooth", block: "start" });
    });
    nav.append(jump);
  }

  const container = $("chapters");
  container.replaceChildren();

  const tiersToRender = activeTier === "all" ? tierList : tierList.filter((t) => t.id === activeTier);
  for (const tier of tiersToRender) {
    const items = visibleChapters.filter((ch) => ch.tier === tier.id);
    if (!items.length) continue;

    const group = el("section", "", `tier-group tier-${tier.id}`);
    const head = el("div", "", "tier-group-head");
    const dot = el("span", "", "tier-dot");
    dot.setAttribute("aria-hidden", "true");
    head.append(dot, el("h2", localized(tier.label)));
    if (tier.description) {
      head.append(el("p", localized(tier.description), "tier-group-desc"));
    }
    group.append(head);

    for (const ch of items) {
      group.append(renderChapter(ch, tierMap));
    }
    container.append(group);
  }
}

function translate() {
  const strings = copy[language];
  document.documentElement.lang = language;
  document.title = `${strings.title} | Hades2Together`;
  for (const node of document.querySelectorAll("[data-string]")) {
    const val = strings[node.dataset.string];
    if (typeof val === "string") node.textContent = val;
  }
  for (const node of document.querySelectorAll("[data-language]")) {
    node.setAttribute("aria-pressed", String(node.dataset.language === language));
  }
  $("chapter-list").setAttribute("aria-label", strings.chapters);
  updateCrossPageLinks();
  if (catalog) renderCatalog();
  else if (approved) $("summary").textContent = strings[loading ? "loading" : "failed"];
}

async function openCollection(focusTitle) {
  if (loading) return;
  approved = true;
  loading = true;
  $("gate").hidden = true;
  $("collection").hidden = false;
  $("retry").hidden = true;
  $("summary").textContent = copy[language].loading;
  if (focusTitle) $("collection-title").focus();

  try {
    const response = await fetch(new URL("./catalog.json", import.meta.url), {
      signal: AbortSignal.timeout(15000),
    });
    if (!response.ok) throw Error("catalog");
    const data = await response.json();
    if (!Array.isArray(data.chapters)) throw Error("chapters");
    catalog = data;
    renderCatalog();
    if (pendingChapter) {
      const target = $(pendingChapter);
      pendingChapter = "";
      if (target) target.scrollIntoView({ behavior: "auto", block: "start" });
    }
  } catch {
    catalog = undefined;
    $("summary").textContent = copy[language].failed;
    $("retry").hidden = false;
  } finally {
    loading = false;
  }
}

$("accept").addEventListener("click", () => {
  acceptSpoilers();
  openCollection(true);
});

$("retry").addEventListener("click", () => openCollection(false));
$("close-lightbox").addEventListener("click", () => lightbox.close());
lightbox.addEventListener("close", () => $("lightbox-image").replaceChildren());
lightbox.addEventListener("click", (event) => {
  if (event.target === lightbox) lightbox.close();
});

for (const button of document.querySelectorAll("[data-language]")) {
  button.addEventListener("click", () => {
    language = button.dataset.language;
    saveLanguage(language);
    translate();
  });
}

translate();
$("accept").disabled = false;
if (hasSpoilerConsent()) openCollection(false);
window.addEventListener("pageshow", (event) => {
  if (event.persisted && approved && !hasSpoilerConsent()) location.reload();
});
