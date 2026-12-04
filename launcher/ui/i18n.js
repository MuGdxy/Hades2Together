// Assetized i18n loader for Hades2Together Launcher UI.
// Loads pure JSON string tables from ./locales/<lang>.json so every visible string
// lives in external locale assets (zero hardcoded UI copy in HTML/JS).
(function () {
  const SUPPORTED = ["zh-CN", "en"];
  const STORAGE_KEY = "h2t.launcher.lang";
  const cache = new Map();
  let currentLang = "zh-CN";
  let dict = {};
  const listeners = new Set();

  function normalizeLang(raw) {
    if (!raw || typeof raw !== "string") return "";
    const low = raw.trim().toLowerCase();
    if (low === "zh" || low.startsWith("zh-")) return "zh-CN";
    if (low === "en" || low.startsWith("en-")) return "en";
    return "";
  }

  function detectInitialLang() {
    const q = new URLSearchParams(location.search).get("lang");
    const fromQuery = normalizeLang(q);
    if (fromQuery) return fromQuery;

    try {
      const saved = normalizeLang(localStorage.getItem(STORAGE_KEY));
      if (saved) return saved;
    } catch (_) {
      // ignore storage errors
    }

    const fromNav = normalizeLang(navigator.language || (navigator.languages && navigator.languages[0]));
    return fromNav || "en";
  }

  async function loadCatalog(lang) {
    const target = SUPPORTED.includes(lang) ? lang : "en";
    if (cache.has(target)) return cache.get(target);
    const res = await fetch(`./locales/${target}.json`, { cache: "no-cache" });
    if (!res.ok) {
      throw new Error(`Failed to load locale asset ./locales/${target}.json (${res.status})`);
    }
    const json = await res.json();
    cache.set(target, json);
    return json;
  }

  function format(template, vars) {
    if (!vars) return template;
    return String(template).replace(/\{([A-Za-z0-9_]+)\}/g, (_, k) =>
      Object.prototype.hasOwnProperty.call(vars, k) ? String(vars[k]) : `{${k}}`
    );
  }

  function t(key, vars, fallback) {
    const val = Object.prototype.hasOwnProperty.call(dict, key) ? dict[key] : fallback;
    if (val === undefined) return key;
    return format(val, vars);
  }

  function applyDom() {
    document.documentElement.lang = currentLang;
    document.title = t("app.title", null, document.title);

    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const key = el.getAttribute("data-i18n");
      if (key) el.textContent = t(key);
    });
    document.querySelectorAll("[data-i18n-placeholder]").forEach((el) => {
      const key = el.getAttribute("data-i18n-placeholder");
      if (key) el.setAttribute("placeholder", t(key));
    });
    document.querySelectorAll("[data-i18n-aria]").forEach((el) => {
      const key = el.getAttribute("data-i18n-aria");
      if (key) el.setAttribute("aria-label", t(key));
    });
    document.querySelectorAll("[data-lang-btn]").forEach((btn) => {
      btn.setAttribute("aria-pressed", String(btn.getAttribute("data-lang-btn") === currentLang));
    });
  }

  async function setLang(lang, persist = true) {
    const target = normalizeLang(lang) || "en";
    dict = await loadCatalog(target);
    currentLang = target;
    if (persist) {
      try {
        localStorage.setItem(STORAGE_KEY, target);
      } catch (_) {
        // ignore
      }
    }
    applyDom();
    listeners.forEach((fn) => {
      try {
        fn(currentLang);
      } catch (_) {
        // ignore listener failure
      }
    });
    return currentLang;
  }

  async function init() {
    const initial = detectInitialLang();
    await setLang(initial, false);
    document.querySelectorAll("[data-lang-btn]").forEach((btn) => {
      btn.addEventListener("click", () => {
        setLang(btn.getAttribute("data-lang-btn"), true);
      });
    });
    return currentLang;
  }

  window.H2T_I18N = {
    t,
    setLang,
    init,
    getLang: () => currentLang,
    onChange: (fn) => listeners.add(fn),
  };
})();
