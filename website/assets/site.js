import en from "../locales/en.js?v=m0-14";
import zhCN from "../locales/zh-CN.js?v=m0-14";
import {
  acceptSpoilers,
  buildStateHash,
  clearSpoilerConsent,
  getInitialLanguage,
  saveLanguage,
} from "./spoilers.js";

const locales = { en, "zh-CN": zhCN };
const releaseApi = "https://api.github.com/repos/MuGdxy/Hades2Together/releases?per_page=100";
const releasesPage = "https://github.com/MuGdxy/Hades2Together/releases";
const installerName = "Hades2Together-Setup.exe";
const modArchivePattern = /^Hades2Together-(?:Launcher|Mod)-[0-9A-Za-z._-]+\.zip$/;
const linuxAssetPattern = /^Hades2Together-[0-9A-Za-z._-]*(?:linux|steamos|deck)[0-9A-Za-z._-]*\.(?:tar\.gz|AppImage|zip)$/i;
const macAssetPattern = /^Hades2Together-[0-9A-Za-z._-]*(?:mac|darwin|osx)[0-9A-Za-z._-]*\.(?:dmg|tar\.gz|zip)$/i;
const assetPath = "/MuGdxy/Hades2Together/releases/download/";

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
const showcaseItems = Array.from(document.querySelectorAll("[data-showcase-item]")).map((item) => ({
  video: item.querySelector("[data-showcase-video]"),
  link: item.querySelector("[data-showcase-link]"),
})).filter((entry) => entry.video);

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

function applyVideoEntryUrl(entry, rawUrl) {
  const videoEl = entry?.video;
  const linkEl = entry?.link;
  if (!videoEl) return;
  const resolved = safeMediaUrl(rawUrl);
  if (!resolved) return;

  const existing = videoEl.querySelector("source");
  if (existing && existing.getAttribute("src") === resolved) {
    if (linkEl) linkEl.href = resolved;
    return;
  }

  videoEl.playsInline = true;
  videoEl.setAttribute("playsinline", "");
  videoEl.setAttribute("webkit-playsinline", "");

  const source = document.createElement("source");
  source.src = resolved;
  source.type = "video/mp4";
  videoEl.replaceChildren(source);
  videoEl.load();

  if (linkEl) {
    linkEl.href = resolved;
  }
}

function initShowcaseVideos() {
  const isSiteHost = /(?:^|\/)site\//.test(location.pathname || "");
  for (const entry of showcaseItems) {
    const src = isSiteHost
      ? (entry.video.dataset.videoSrc || entry.video.dataset.releaseUrl || "")
      : (entry.video.dataset.releaseUrl || entry.video.dataset.videoSrc || "");
    if (src) applyVideoEntryUrl(entry, src);
    entry.video.addEventListener("play", () => {
      for (const other of showcaseItems) {
        if (other.video !== entry.video && !other.video.paused) {
          other.video.pause();
        }
      }
    });
  }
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
  const values = {
    tag: release.tag || "",
    releaseType,
    assetName: release.assetName || installerName,
    os: userOS.label,
  };
  const format = (template) =>
    String(template || "").replace(/\{(tag|releaseType|assetName|os)\}/g, (_, key) => values[key]);

  if (releaseTitle) releaseTitle.textContent = format(copy[`${release.status}Title`]);
  if (releaseDetail) releaseDetail.textContent = format(copy[`${release.status}Detail`]);

  const directUrl = release.url || "";
  if (installerLink) {
    installerLink.hidden = false;
    if (directUrl && release.nativeForOS) {
      installerLink.href = directUrl;
      installerLink.textContent = format(copy.heroDownloadOSReady);
    } else if (directUrl) {
      installerLink.href = directUrl;
      installerLink.textContent = format(copy.heroDownloadReady);
    } else {
      installerLink.href = releasesPage;
      installerLink.textContent = format(copy.heroActionOS);
    }
  }

  if (releaseDetail && directUrl && !release.nativeForOS) {
    releaseDetail.textContent = format(copy.heroMetaOtherOS);
  } else if (releaseDetail && directUrl && release.nativeForOS) {
    releaseDetail.textContent = format(copy.heroMetaNative);
  }

  if (heroDownloadBtn) {
    if (directUrl && release.nativeForOS) {
      heroDownloadBtn.href = directUrl;
      heroDownloadBtn.textContent = format(copy.heroDownloadOSReady);
    } else if (directUrl) {
      heroDownloadBtn.href = directUrl;
      heroDownloadBtn.textContent = format(copy.heroDownloadReady);
    } else {
      heroDownloadBtn.href = releasesPage;
      heroDownloadBtn.textContent = format(copy.heroActionOS);
    }
  }

  if (heroReleaseMeta) {
    if (directUrl && release.nativeForOS) {
      heroReleaseMeta.textContent = format(copy.heroMetaNative);
    } else if (directUrl) {
      heroReleaseMeta.textContent = format(copy.heroMetaOtherOS);
    } else if (release.status === "loading") {
      heroReleaseMeta.textContent = format(copy.heroMetaLoading);
    } else {
      heroReleaseMeta.textContent = format(copy.heroMetaFallback);
    }
  }
}

function findInstaller(assets) {
  let winExe = null;
  let winZip = null;
  let linuxAsset = null;
  let macAsset = null;

  for (const asset of assets) {
    if (asset?.state !== "uploaded" || typeof asset?.name !== "string") continue;
    let href = "";
    try {
      const url = new URL(asset.browser_download_url);
      if (url.origin === "https://github.com" && url.pathname.startsWith(assetPath)
          && url.pathname.endsWith(`/${asset.name}`)) {
        href = url.href;
      }
    } catch {
      continue;
    }
    if (!href) continue;

    if (asset.name === installerName) {
      winExe = { url: href, assetName: asset.name };
    } else if (linuxAssetPattern.test(asset.name)) {
      if (!linuxAsset) linuxAsset = { url: href, assetName: asset.name };
    } else if (macAssetPattern.test(asset.name)) {
      if (!macAsset) macAsset = { url: href, assetName: asset.name };
    } else if (modArchivePattern.test(asset.name)) {
      if (!winZip) winZip = { url: href, assetName: asset.name };
    }
  }

  const winPick = winExe || winZip;
  if (userOS.id === "steamdeck" || userOS.id === "linux") {
    if (linuxAsset) return { ...linuxAsset, nativeForOS: true };
    if (winPick) return { ...winPick, nativeForOS: false };
  } else if (userOS.id === "macos") {
    if (macAsset) return { ...macAsset, nativeForOS: true };
    if (winPick) return { ...winPick, nativeForOS: false };
  } else if (winPick) {
    return { ...winPick, nativeForOS: true };
  }
  return null;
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
    if (!isSiteHost) {
      for (const entry of showcaseItems) {
        const assetName = entry.video.dataset.releaseAsset;
        if (!assetName) continue;
        const ghVideoUrl = findReleaseAsset(releases, assetName);
        if (ghVideoUrl) applyVideoEntryUrl(entry, ghVideoUrl);
      }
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
          nativeForOS: found.nativeForOS,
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

initShowcaseVideos();
renderLanguage();
for (const trigger of storyTriggers) trigger.disabled = false;
release = await fetchRelease();
renderRelease();
