import { acceptSpoilers, hasSpoilerConsent } from "../assets/spoilers.js";

const copy = {
  en: {
    skip: "Skip to content", back: "Back to downloads", cancel: "Return to downloads",
    warning: "Story spoilers ahead", warningDetail: "These screenshots and videos reveal major encounters and the ending of Hades II. Continue to the milestone gallery?",
    accept: "Show story media", title: "Story milestones", loading: "Loading the gallery…",
    failed: "The media catalog could not be loaded.", retry: "Retry", close: "Close",
    count: (chapters, photos, videos) => chapters + " milestones · " + photos + " screenshots · " + videos + " videos",
    recording: "Recorded in OBS at 1080p60. Each clip identifies its game view.", archive: "Download the media collection", highlights: "Highlights video", overview: "Screenshot overview",
    release: "GitHub Release", before: "Before", action: "Action", after: "After", photo: "Download screenshot",
    video: "Download video", zoom: "Enlarge screenshot", chapters: "Milestones",
  },
  "zh-CN": {
    skip: "跳到主要内容", back: "返回下载页", cancel: "返回下载页", warning: "查看前请确认剧透",
    warningDetail: "截图和视频会展示《哈迪斯 II》的重要遭遇与结局。要继续进入剧情里程碑图集吗？",
    accept: "确认查看剧透内容", title: "剧情里程碑", loading: "正在读取图集…",
    failed: "未能读取媒体索引。", retry: "重试", close: "关闭",
    count: (chapters, photos, videos) => chapters + " 个里程碑 · " + photos + " 张截图 · " + videos + " 段视频",
    recording: "视频由 OBS 以 1080p60 录制。每段下方注明游戏视角。", archive: "下载完整媒体包", highlights: "精华视频", overview: "截图总览", release: "GitHub 发布页",
    before: "前置条件", action: "操作", after: "结果", photo: "下载截图", video: "下载视频",
    zoom: "放大截图", chapters: "里程碑目录",
  },
};

const $ = (id) => document.getElementById(id);
let language = /^zh(?:-|$)/i.test(navigator.language) ? "zh-CN" : "en";
try {
  const saved = localStorage.getItem("h2t-download-language");
  if (Object.hasOwn(copy, saved)) language = saved;
} catch {
  // The locale can still be selected for the current page.
}

let catalog;
let approved = false;
let loading = false;
const lightbox = $("lightbox");

function element(tag, text, className) {
  const node = document.createElement(tag);
  if (text) node.textContent = text;
  if (className) node.className = className;
  return node;
}

function assetUrl(value, releasePage = false) {
  try {
    const url = new URL(value);
    const prefix = "/MuGdxy/Hades2Together/releases/" + (releasePage ? "tag/" : "download/");
    if (url.origin === "https://github.com" && url.pathname.startsWith(prefix)) return url.href;
  } catch {
    // Ignore incomplete entries while keeping the remaining catalog usable.
  }
}

function link(text, url, className) {
  const anchor = element("a", text, className);
  anchor.href = url;
  anchor.target = "_blank";
  anchor.rel = "noopener noreferrer";
  return anchor;
}

function showPhoto(url, caption) {
  const image = element("img");
  image.alt = caption;
  image.src = url;
  $("lightbox-image").replaceChildren(image);
  $("lightbox-caption").textContent = caption;
  lightbox.showModal();
}

function mediaFigure(item) {
  const url = assetUrl(item.url);
  if (!url || !["photo", "video"].includes(item.kind)) return;
  const strings = copy[language];
  const figure = element("figure");
  if (item.kind === "photo") {
    const button = element("button", "", "photo-button");
    button.type = "button";
    button.setAttribute("aria-label", strings.zoom + " · " + item.caption);
    const image = element("img", "", "media-visual");
    image.loading = "lazy";
    image.decoding = "async";
    image.alt = item.caption;
    image.src = url;
    button.append(image);
    button.addEventListener("click", () => showPhoto(url, item.caption));
    figure.append(button);
  } else {
    const video = element("video", "", "media-visual");
    video.controls = true;
    video.playsInline = true;
    video.preload = "none";
    video.setAttribute("aria-label", item.caption);
    video.src = url;
    figure.append(video);
  }
  const caption = element("figcaption", item.caption);
  caption.lang = "zh-CN";
  if (item.origin) caption.append(element("span", item.origin, "media-origin"));
  figure.append(caption, link(strings[item.kind], url, "media-download"));
  return figure;
}

function renderCatalog() {
  const strings = copy[language];
  $("summary").textContent = strings.count(catalog.chapters.length, catalog.photoCount, catalog.videoCount);
  const downloads = $("collection-links");
  const contents = $("chapter-list");
  const chapters = $("chapters");
  downloads.replaceChildren();
  contents.replaceChildren();
  chapters.replaceChildren();
  for (const [urlKey, textKey] of [["downloadUrl", "archive"], ["highlightUrl", "highlights"], ["overviewUrl", "overview"], ["releaseUrl", "release"]]) {
    const url = assetUrl(catalog[urlKey], urlKey === "releaseUrl");
    if (url) downloads.append(link(strings[textKey], url, "button " + (urlKey === "downloadUrl" ? "button-primary" : "button-secondary")));
  }
  for (const item of catalog.chapters) {
    const section = element("section", "", "chapter");
    section.id = item.id;
    const jump = element("a", item.title);
    jump.lang = "zh-CN";
    jump.href = "#" + encodeURIComponent(item.id);
    contents.append(jump);
    const heading = element("h2", item.title);
    heading.lang = "zh-CN";
    const facts = element("dl");
    for (const key of ["before", "action", "after"]) {
      const pair = element("div");
      const value = element("dd", item[key]);
      value.lang = "zh-CN";
      pair.append(element("dt", strings[key]), value);
      facts.append(pair);
    }
    const grid = element("div", "", "media-grid");
    for (const entry of item.media ?? []) {
      const figure = mediaFigure(entry);
      if (figure) grid.append(figure);
    }
    section.append(heading, facts, grid);
    chapters.append(section);
  }
}

function translate() {
  const strings = copy[language];
  document.documentElement.lang = language;
  document.title = strings.title + " | Hades2Together";
  for (const node of document.querySelectorAll("[data-string]")) node.textContent = strings[node.dataset.string];
  for (const node of document.querySelectorAll("[data-language]")) node.setAttribute("aria-pressed", String(node.dataset.language === language));
  $("chapter-list").setAttribute("aria-label", strings.chapters);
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
    const response = await fetch(new URL("./catalog.json", import.meta.url), { signal: AbortSignal.timeout(15000) });
    if (!response.ok) throw Error("catalog");
    const data = await response.json();
    if (!Array.isArray(data.chapters)) throw Error("chapters");
    catalog = data;
    renderCatalog();
    if (location.hash) $(location.hash.slice(1))?.scrollIntoView();
  } catch {
    catalog = undefined;
    $("summary").textContent = copy[language].failed;
    $("retry").hidden = false;
  } finally {
    loading = false;
  }
}

$("accept").addEventListener("click", () => { acceptSpoilers(); openCollection(true); });
$("retry").addEventListener("click", () => openCollection(false));
$("close-lightbox").addEventListener("click", () => lightbox.close());
lightbox.addEventListener("close", () => $("lightbox-image").replaceChildren());
for (const button of document.querySelectorAll("[data-language]")) {
  button.addEventListener("click", () => {
    language = button.dataset.language;
    try { localStorage.setItem("h2t-download-language", language); } catch { /* Use an in-memory preference. */ }
    translate();
  });
}

translate();
$("accept").disabled = false;
if (hasSpoilerConsent()) openCollection(false);
window.addEventListener("pageshow", (event) => {
  if (event.persisted && approved && !hasSpoilerConsent()) location.reload();
});
