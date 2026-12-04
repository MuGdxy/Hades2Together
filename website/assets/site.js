import en from "../locales/en.js";
import zhCN from "../locales/zh-CN.js";
import {
  acceptSpoilers,
  buildStateHash,
  clearSpoilerConsent,
  getInitialLanguage,
  saveLanguage,
} from "./spoilers.js";

const locales = { en, "zh-CN": zhCN };
const releaseApi = "https://api.github.com/repos/MuGdxy/Hades2Together/releases?per_page=100";
const installerName = "Hades2Together-Setup.exe";
const modArchivePattern = /^Hades2Together-Mod-[0-9A-Za-z._-]+\.zip$/;
const assetPath = "/MuGdxy/Hades2Together/releases/download/";

const copyElements = document.querySelectorAll("[data-copy]");
const languageButtons = document.querySelectorAll("[data-language]");
const releaseTitle = document.querySelector("#release-title");
const releaseDetail = document.querySelector("#release-detail");
const installerLink = document.querySelector("#installer-link");
const heroDownloadBtn = document.querySelector("#hero-download-btn");
const heroReleaseMeta = document.querySelector("#hero-release-meta");
const storyTriggers = document.querySelectorAll("[data-open-milestones]");
const techLinks = document.querySelectorAll("[data-tech-link]");
const launcherLinks = document.querySelectorAll("[data-launcher-link]");
const storyWarning = document.querySelector("#story-warning");
const showcaseVideo = document.querySelector("#showcase-video");
const showcaseVideoLink = document.querySelector("#showcase-video-link");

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

function applyShowcaseVideoUrl(rawUrl) {
  if (!showcaseVideo) return;
  const resolved = safeMediaUrl(rawUrl);
  if (!resolved) return;

  const existing = showcaseVideo.querySelector("source");
  if (existing && existing.getAttribute("src") === resolved) {
    if (showcaseVideoLink) showcaseVideoLink.href = resolved;
    return;
  }

  showcaseVideo.playsInline = true;
  showcaseVideo.setAttribute("playsinline", "");
  showcaseVideo.setAttribute("webkit-playsinline", "");

  const source = document.createElement("source");
  source.src = resolved;
  source.type = "video/mp4";
  showcaseVideo.replaceChildren(source);
  showcaseVideo.load();

  if (showcaseVideoLink) {
    showcaseVideoLink.href = resolved;
  }
}

function initShowcaseVideo() {
  if (!showcaseVideo) return;
  const src = showcaseVideo.dataset.videoSrc || "";
  if (src) applyShowcaseVideoUrl(src);
}

function findReleaseAsset(releases, fileName) {
  if (!fileName || !Array.isArray(releases)) return "";
  for (const item of releases) {
    if (item?.draft !== false || !item.tag_name) continue;
    for (const asset of item.assets ?? []) {
      if (asset?.name !== fileName || asset.state !== "uploaded") continue;
      try {
        const url = new URL(asset.browser_download_url);
        if (url.origin === "https://github.com"
            && url.pathname.startsWith(assetPath)
            && url.pathname.endsWith(`/${fileName}`)) {
          return url.href;
        }
      } catch {
        // Skip malformed asset URLs.
      }
    }
  }
  return "";
}

let activeTrigger = null;
let pendingTier = "";
let language = getInitialLanguage();
let release = { status: "loading" };

for (const trigger of storyTriggers) {
  trigger.addEventListener("click", () => {
    activeTrigger = trigger;
    pendingTier = trigger.dataset.tier || "";
    clearSpoilerConsent();
    storyWarning.returnValue = "";
    storyWarning.showModal();
  });
}

storyWarning.addEventListener("close", () => {
  if (storyWarning.returnValue !== "accept") {
    activeTrigger?.focus();
    pendingTier = "";
    return;
  }
  acceptSpoilers();
  const hash = buildStateHash({ lang: language, spoilers: true, tier: pendingTier });
  location.assign(`./milestones/${hash}`);
});

function renderLanguage() {
  const copy = locales[language];
  document.documentElement.lang = language;

  for (const element of copyElements) {
    const key = element.dataset.copy;
    const value = copy[key];
    if (value === undefined) continue;
    const attribute = element.dataset.attribute;
    if (attribute) {
      element.setAttribute(attribute, value);
    } else {
      element.textContent = value;
    }
  }

  for (const button of languageButtons) {
    button.setAttribute("aria-pressed", String(button.dataset.language === language));
  }

  const techHref = `./tech/${buildStateHash({ lang: language })}`;
  for (const anchor of techLinks) {
    anchor.href = techHref;
  }

  const launcherHref = `./launcher/${buildStateHash({ lang: language })}`;
  for (const anchor of launcherLinks) {
    anchor.href = launcherHref;
  }

  renderRelease();
}

function renderRelease() {
  const copy = locales[language];
  const releaseType = copy[release.prerelease ? "prerelease" : "release"];
  const values = { tag: release.tag || "", releaseType, assetName: release.assetName || installerName };
  const format = (template) => template.replace(/\{(tag|releaseType|assetName)\}/g, (_, key) => values[key]);

  releaseTitle.textContent = format(copy[`${release.status}Title`]);
  releaseDetail.textContent = format(copy[`${release.status}Detail`]);

  if (release.url) {
    installerLink.href = release.url;
    if (heroDownloadBtn) {
      heroDownloadBtn.href = release.url;
      heroDownloadBtn.textContent = format(copy.heroDownloadReady);
    }
    if (heroReleaseMeta) {
      heroReleaseMeta.textContent = `${format(copy.readyTitle)} · ${format(copy.readyDetail)}`;
    }
  } else {
    installerLink.removeAttribute("href");
    if (heroDownloadBtn) {
      heroDownloadBtn.href = release.status === "loading"
        ? "#download"
        : "https://github.com/MuGdxy/Hades2Together/releases";
      heroDownloadBtn.textContent = copy.heroAction;
    }
    if (heroReleaseMeta) {
      heroReleaseMeta.textContent = release.status === "loading"
        ? copy.loadingTitle
        : format(copy[`${release.status}Title`]);
    }
  }
  installerLink.hidden = !release.url;
}

function findInstaller(assets) {
  let fallbackMod = null;
  for (const asset of assets) {
    if (asset?.state !== "uploaded" || typeof asset?.name !== "string") continue;
    const isExe = asset.name === installerName;
    const isModZip = !isExe && modArchivePattern.test(asset.name);
    if (!isExe && !isModZip) continue;

    try {
      const url = new URL(asset.browser_download_url);
      if (url.origin === "https://github.com" && url.pathname.startsWith(assetPath)
          && url.pathname.endsWith(`/${asset.name}`)) {
        if (isExe) return { url: url.href, assetName: asset.name };
        if (!fallbackMod) fallbackMod = { url: url.href, assetName: asset.name };
      }
    } catch {
      // Skip malformed download URLs.
    }
  }
  return fallbackMod;
}

async function fetchRelease() {
  try {
    const response = await fetch(releaseApi, {
      headers: { Accept: "application/vnd.github+json" },
      signal: AbortSignal.timeout(8000),
    });

    if (response.status === 429) return { status: "limited" };
    if (response.status === 403) {
      const body = await response.json().catch(() => null);
      if (response.headers.get("x-ratelimit-remaining") === "0"
          || response.headers.has("retry-after")
          || /rate limit/i.test(body?.message ?? "")) {
        return { status: "limited" };
      }
    }
    if (!response.ok) return { status: "error" };

    const releases = await response.json();
    if (!Array.isArray(releases)) return { status: "error" };
    const isSiteHost = /(?:^|\/)site\//.test(location.pathname || "");
    if (!isSiteHost && showcaseVideo?.dataset.releaseAsset) {
      const ghVideoUrl = findReleaseAsset(releases, showcaseVideo.dataset.releaseAsset);
      if (ghVideoUrl) applyShowcaseVideoUrl(ghVideoUrl);
    }
    if (!releases.length) return { status: "empty" };
    const [latest] = releases;
    if (latest?.draft !== false || !latest.tag_name) return { status: "error" };

    for (const item of releases) {
      if (item?.draft !== false || !item.tag_name) continue;
      const found = findInstaller(item.assets ?? []);
      if (found) {
        return {
          status: "ready",
          tag: item.tag_name,
          prerelease: item.prerelease,
          url: found.url,
          assetName: found.assetName,
        };
      }
    }
    return { status: "missing", tag: latest.tag_name, prerelease: latest.prerelease };
  } catch {
    return { status: "error" };
  }
}

for (const button of languageButtons) {
  button.addEventListener("click", () => {
    language = button.dataset.language;
    saveLanguage(language);
    renderLanguage();
  });
}

initShowcaseVideo();
renderLanguage();
for (const trigger of storyTriggers) trigger.disabled = false;
release = await fetchRelease();
renderRelease();
