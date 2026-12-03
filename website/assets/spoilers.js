const consentKey = "h2t-story-media-spoilers";
const languageKey = "h2t-download-language";
const supportedLanguages = new Set(["en", "zh-CN"]);

function parseStateParams() {
  const result = new URLSearchParams();
  try {
    const query = new URLSearchParams(location.search);
    for (const [k, v] of query.entries()) result.set(k, v);
  } catch {
    // Ignore malformed query strings.
  }
  try {
    const rawHash = location.hash ? location.hash.slice(1) : "";
    if (rawHash.includes("=")) {
      const hashParams = new URLSearchParams(rawHash);
      for (const [k, v] of hashParams.entries()) result.set(k, v);
    }
  } catch {
    // Ignore non-parameter hashes such as section anchors.
  }
  return result;
}

export function getInitialLanguage() {
  const params = parseStateParams();
  const fromUrl = params.get("lang");
  if (fromUrl && supportedLanguages.has(fromUrl)) return fromUrl;

  try {
    const saved = localStorage.getItem(languageKey);
    if (saved && supportedLanguages.has(saved)) return saved;
  } catch {
    // Storage is unavailable in sandboxed opaque-origin previews.
  }

  return /^zh(?:-|$)/i.test(navigator.language || "") ? "zh-CN" : "en";
}

export function saveLanguage(lang) {
  if (!supportedLanguages.has(lang)) return;
  try {
    localStorage.setItem(languageKey, lang);
  } catch {
    // Sandbox fallback: state is still carried via in-memory variable and cross-page URL hash.
  }
}

export function getRequestedChapter() {
  const params = parseStateParams();
  const fromParam = params.get("chapter");
  if (fromParam) return fromParam;
  const rawHash = location.hash ? location.hash.slice(1) : "";
  if (rawHash && !rawHash.includes("=")) {
    try {
      return decodeURIComponent(rawHash);
    } catch {
      return rawHash;
    }
  }
  return "";
}

export function getRequestedTier() {
  const params = parseStateParams();
  return params.get("tier") || "";
}

export function hasSpoilerConsent() {
  const params = parseStateParams();
  const fromUrl = params.get("spoilers");
  if (fromUrl === "1" || fromUrl === "accepted" || fromUrl === "true") {
    return true;
  }

  try {
    return sessionStorage.getItem(consentKey) === "accepted";
  } catch {
    return false;
  }
}

export function acceptSpoilers() {
  try {
    sessionStorage.setItem(consentKey, "accepted");
  } catch {
    // Sandbox fallback: URL hash passes consent to ./milestones/.
  }
}

export function clearSpoilerConsent() {
  try {
    sessionStorage.removeItem(consentKey);
  } catch {
    // Storage is optional for the confirmation dialog.
  }
}

export function buildStateHash({ lang, spoilers, tier, chapter } = {}) {
  const params = new URLSearchParams();
  if (lang && supportedLanguages.has(lang)) params.set("lang", lang);
  if (spoilers) params.set("spoilers", "1");
  if (tier && tier !== "all") params.set("tier", tier);
  if (chapter) params.set("chapter", chapter);
  const encoded = params.toString();
  return encoded ? `#${encoded}` : "";
}
