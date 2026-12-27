(() => {
  const REPO = "IvanWithSuccess/folded-app";
  const STORAGE_KEY = "folded-site-lang";

  // 0. Language Switching (English default, Russian optional)
  const i18n = window.FOLDED_I18N || { en: {}, ru: {} };
  const originalEn = {
    title: document.title,
    description: document.querySelector('meta[name="description"]')?.getAttribute("content") || "",
    text: new Map(),
    html: new Map(),
    placeholder: new Map(),
    aria: new Map(),
    caption: new Map(),
    alt: new Map()
  };

  for (const el of document.querySelectorAll("[data-i18n]")) {
    originalEn.text.set(el.dataset.i18n, el.textContent);
  }
  for (const el of document.querySelectorAll("[data-i18n-html]")) {
    originalEn.html.set(el.dataset.i18nHtml, el.innerHTML);
  }
  for (const el of document.querySelectorAll("[data-i18n-placeholder]")) {
    originalEn.placeholder.set(el.dataset.i18nPlaceholder, el.getAttribute("placeholder") || "");
  }
  for (const el of document.querySelectorAll("[data-i18n-aria]")) {
    originalEn.aria.set(el.dataset.i18nAria, el.getAttribute("aria-label") || "");
  }
  for (const el of document.querySelectorAll("[data-i18n-caption]")) {
    originalEn.caption.set(el.dataset.i18nCaption, el.dataset.caption || "");
  }
  for (const el of document.querySelectorAll("[data-i18n-alt]")) {
    originalEn.alt.set(el.dataset.i18nAlt, el.getAttribute("alt") || "");
  }

  let currentLang = "en";

  function resolveInitialLanguage() {
    const params = new URLSearchParams(window.location.search);
    const q = params.get("lang");
    if (q === "ru" || q === "en") return q;
    try {
      const saved = localStorage.getItem(STORAGE_KEY);
      if (saved === "ru" || saved === "en") return saved;
    } catch {
      // Ignore storage access errors in private browsing
    }
    return "en";
  }

  function t(key, fallback) {
    if (currentLang === "ru" && i18n.ru && Object.prototype.hasOwnProperty.call(i18n.ru, key)) {
      return i18n.ru[key];
    }
    if (originalEn.text.has(key)) return originalEn.text.get(key);
    return fallback;
  }

  function applyLanguage(lang, persist = false) {
    currentLang = lang === "ru" ? "ru" : "en";
    const dict = currentLang === "ru" ? (i18n.ru || {}) : null;

    document.documentElement.lang = currentLang;
    document.title = (dict && dict["meta.title"]) || originalEn.title;
    const metaDesc = document.querySelector('meta[name="description"]');
    if (metaDesc) {
      metaDesc.setAttribute("content", (dict && dict["meta.description"]) || originalEn.description);
    }

    for (const el of document.querySelectorAll("[data-i18n]")) {
      const key = el.dataset.i18n;
      el.textContent = (dict && dict[key]) || originalEn.text.get(key) || el.textContent;
    }
    for (const el of document.querySelectorAll("[data-i18n-html]")) {
      const key = el.dataset.i18nHtml;
      el.innerHTML = (dict && dict[key]) || originalEn.html.get(key) || el.innerHTML;
    }
    for (const el of document.querySelectorAll("[data-i18n-placeholder]")) {
      const key = el.dataset.i18nPlaceholder;
      el.setAttribute("placeholder", (dict && dict[key]) || originalEn.placeholder.get(key) || "");
    }
    for (const el of document.querySelectorAll("[data-i18n-aria]")) {
      const key = el.dataset.i18nAria;
      el.setAttribute("aria-label", (dict && dict[key]) || originalEn.aria.get(key) || "");
    }
    for (const el of document.querySelectorAll("[data-i18n-caption]")) {
      const key = el.dataset.i18nCaption;
      el.dataset.caption = (dict && dict[key]) || originalEn.caption.get(key) || "";
    }
    for (const el of document.querySelectorAll("[data-i18n-alt]")) {
      const key = el.dataset.i18nAlt;
      el.setAttribute("alt", (dict && dict[key]) || originalEn.alt.get(key) || "");
    }
    for (const img of document.querySelectorAll('img[src^="assets/screenshots/"]')) {
      const current = img.getAttribute("src") || "";
      const fileName = current.split("/").pop();
      if (!fileName) continue;
      const targetSrc = currentLang === "ru"
        ? `assets/screenshots/ru/${fileName}`
        : `assets/screenshots/${fileName}`;
      if (current !== targetSrc) {
        img.setAttribute("src", targetSrc);
      }
    }

    for (const btn of document.querySelectorAll(".lang-btn")) {
      btn.setAttribute("aria-pressed", String(btn.dataset.lang === currentLang));
    }

    if (typeof window.__foldedSyncFaqToggle === "function") {
      window.__foldedSyncFaqToggle();
    }

    if (persist) {
      try {
        localStorage.setItem(STORAGE_KEY, currentLang);
      } catch {
        // Ignore storage errors
      }
      const url = new URL(window.location.href);
      if (currentLang === "en") {
        url.searchParams.delete("lang");
      } else {
        url.searchParams.set("lang", currentLang);
      }
      history.replaceState(null, "", url.toString());
    }
  }

  for (const btn of document.querySelectorAll(".lang-btn")) {
    btn.addEventListener("click", () => applyLanguage(btn.dataset.lang, true));
  }

  // 1. Fetch latest GitHub Release tag & direct DMG download link (graceful fallback to /releases/latest)
  async function hydrateLatestRelease() {
    try {
      const res = await fetch(`https://api.github.com/repos/${REPO}/releases/latest`, {
        headers: { Accept: "application/vnd.github+json" }
      });
      if (!res.ok) return;
      const data = await res.json();
      if (!data || !data.tag_name) return;

      const dmg = (data.assets || []).find(a =>
        typeof a.name === "string" && a.name.toLowerCase().endsWith(".dmg") &&
        typeof a.browser_download_url === "string" && a.browser_download_url.startsWith("https://")
      );
      const href = dmg ? dmg.browser_download_url : data.html_url;
      for (const link of document.querySelectorAll("[data-download-dmg]")) {
        link.href = href;
      }
      for (const badge of document.querySelectorAll("[data-release-tag]")) {
        badge.textContent = data.tag_name;
      }
    } catch {
      // Silent fallback to static /releases/latest link
    }
  }
  hydrateLatestRelease();

  // 2. Interactive Video Presentation Chapters
  const video = document.getElementById("presentation-video");
  const chapterBtns = Array.from(document.querySelectorAll(".chapter-btn"));
  if (video && chapterBtns.length) {
    chapterBtns.forEach(btn => {
      btn.addEventListener("click", () => {
        const sec = Number(btn.dataset.time || 0);
        video.currentTime = sec;
        video.play().catch(() => {});
        updateActiveChapter(sec);
      });
    });

    function updateActiveChapter(time) {
      let current = chapterBtns[0];
      for (const btn of chapterBtns) {
        if (time >= Number(btn.dataset.time || 0) - 0.15) {
          current = btn;
        }
      }
      for (const btn of chapterBtns) {
        btn.setAttribute("aria-current", btn === current ? "true" : "false");
      }
    }

    video.addEventListener("timeupdate", () => updateActiveChapter(video.currentTime));
  }

  // 3. Native <dialog> Screenshot Lightbox (with Safari fallback for closedby="any")
  const lightbox = document.getElementById("screenshot-lightbox");
  const lightboxImg = document.getElementById("lightbox-img");
  const lightboxTitle = document.getElementById("lightbox-title");

  if (lightbox && lightboxImg && lightboxTitle) {
    for (const trigger of document.querySelectorAll(".screen-shot-btn")) {
      trigger.addEventListener("click", () => {
        const img = trigger.querySelector("img");
        if (!img) return;
        lightboxImg.src = img.currentSrc || img.src;
        lightboxImg.alt = img.alt;
        lightboxTitle.textContent = trigger.dataset.caption || img.alt;
        lightbox.showModal();
      });
    }

    // Backdrop click fallback for browsers without native <dialog closedby="any"> (Safari)
    if (!("closedBy" in HTMLDialogElement.prototype)) {
      const outside = (e, dlg) => {
        const r = dlg.getBoundingClientRect();
        return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
      };
      let pressedOutside = false;
      lightbox.addEventListener("pointerdown", e => {
        pressedOutside = outside(e, lightbox);
      });
      lightbox.addEventListener("pointerup", e => {
        if (pressedOutside && outside(e, lightbox)) {
          lightbox.close();
        }
      });
    }
  }

  // 4. Instant Search Filter across Button Guide & Troubleshooting FAQ
  const searchInput = document.getElementById("docs-search");
  const guideCards = Array.from(document.querySelectorAll(".screen-card"));
  const faqItems = Array.from(document.querySelectorAll("#troubleshooting-accordion > details"));
  const emptyGuide = document.getElementById("guide-empty");
  const emptyFaq = document.getElementById("faq-empty");

  if (searchInput) {
    searchInput.addEventListener("input", () => {
      const q = searchInput.value.trim().toLowerCase();

      let visibleGuides = 0;
      for (const card of guideCards) {
        const text = card.textContent.toLowerCase();
        const match = !q || text.includes(q);
        card.classList.toggle("is-hidden", !match);
        if (match) visibleGuides++;
      }
      if (emptyGuide) emptyGuide.classList.toggle("is-visible", visibleGuides === 0);

      let visibleFaqs = 0;
      for (const item of faqItems) {
        const text = item.textContent.toLowerCase();
        const match = !q || text.includes(q);
        item.classList.toggle("is-hidden", !match);
        if (match) {
          visibleFaqs++;
          if (q.length >= 2) item.open = true;
        }
      }
      if (emptyFaq) emptyFaq.classList.toggle("is-visible", visibleFaqs === 0);
    });
  }

  // 5. Expand / Collapse All button for Troubleshooting Accordion
  const toggleAllBtn = document.getElementById("toggle-all-faq");
  if (toggleAllBtn && faqItems.length) {
    const syncToggleLabel = () => {
      const allOpen = faqItems.every(d => d.open);
      toggleAllBtn.setAttribute("aria-expanded", String(allOpen));
      toggleAllBtn.textContent = allOpen
        ? t("faq.collapseAll", "Collapse all")
        : t("faq.expandAll", "Expand all");
    };
    window.__foldedSyncFaqToggle = syncToggleLabel;

    toggleAllBtn.addEventListener("click", () => {
      const expand = toggleAllBtn.getAttribute("aria-expanded") !== "true";
      for (const d of faqItems) {
        if (!d.classList.contains("is-hidden")) d.open = expand;
      }
      syncToggleLabel();
    });

    document.addEventListener("toggle", e => {
      if (e.target && e.target.matches && e.target.matches("#troubleshooting-accordion > details")) {
        syncToggleLabel();
      }
    }, { capture: true });
  }

  // 6. Dedicated Step-by-Step Guide: Instant Search & Scrollspy TOC (guide.html)
  const tutorialSearch = document.getElementById("tutorial-search");
  const chapters = Array.from(document.querySelectorAll(".chapter-section"));
  const tutorialEmpty = document.getElementById("tutorial-empty");

  if (tutorialSearch && chapters.length) {
    tutorialSearch.addEventListener("input", () => {
      const q = tutorialSearch.value.trim().toLowerCase();
      let visibleChapters = 0;

      for (const ch of chapters) {
        const cards = Array.from(ch.querySelectorAll(".step-card"));
        const chapterHeadText = (ch.querySelector(".chapter-head")?.textContent || "").toLowerCase();
        const headMatches = q && chapterHeadText.includes(q);
        let visibleCards = 0;

        for (const card of cards) {
          const match = !q || headMatches || card.textContent.toLowerCase().includes(q);
          card.classList.toggle("is-hidden", !match);
          if (match) visibleCards++;
        }

        const showChapter = !q || visibleCards > 0;
        ch.classList.toggle("is-hidden", !showChapter);
        if (showChapter) visibleChapters++;
      }

      if (tutorialEmpty) {
        tutorialEmpty.classList.toggle("is-visible", visibleChapters === 0);
      }
    });
  }

  const tocLinks = Array.from(document.querySelectorAll(".guide-toc-nav a[href^='#']"));
  if (tocLinks.length && chapters.length) {
    if (typeof CSS !== "undefined" && CSS.supports && CSS.supports("scroll-target-group: auto")) {
      const syncAriaCurrent = () => {
        const active = document.querySelector(".guide-toc-nav a:target-current");
        for (const link of tocLinks) {
          link.setAttribute("aria-current", link === active ? "true" : "false");
        }
      };
      syncAriaCurrent();
      document.addEventListener("scrollend", syncAriaCurrent);
    } else if ("IntersectionObserver" in window) {
      const setActive = (id) => {
        for (const link of tocLinks) {
          const isActive = link.getAttribute("href") === `#${id}`;
          link.classList.toggle("target-current", isActive);
          link.setAttribute("aria-current", isActive ? "true" : "false");
        }
      };
      setActive(chapters[0].id);
      const observer = new IntersectionObserver((entries) => {
        const visible = entries.filter(e => e.isIntersecting);
        if (visible.length) {
          visible.sort((a, b) => a.boundingClientRect.top - b.boundingClientRect.top);
          setActive(visible[0].target.id);
        }
      }, { rootMargin: "-18% 0px -62% 0px", threshold: 0 });
      for (const ch of chapters) observer.observe(ch);
    }
  }

  // Apply initial language (English by default, or ?lang=ru / saved preference)
  applyLanguage(resolveInitialLanguage(), false);
})();
