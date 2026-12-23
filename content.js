// Gradient Reader content script.
//
// Wrapped in an IIFE with an injection guard: the manifest injects this on every
// page load, and the popup also injects it on demand into tabs that were already
// open when the extension loaded. Both paths share one isolated world, so the
// guard must prevent a second init (which would also re-declare the palettes).
//
// There is no manual light/dark/auto switch: the palette always follows what the
// page actually looks like, and is re-evaluated whenever the site changes theme.
(() => {
  if (window.__gradientReaderInjected) return;
  window.__gradientReaderInjected = true;

  const lightSequence = [
    { start: [0, 0, 0], end: [255, 0, 0] },       // Black -> Red
    { start: [255, 0, 0], end: [0, 0, 255] },     // Red -> Blue
    { start: [0, 0, 255], end: [0, 0, 0] },       // Blue -> Black
  ];

  // Dark mode gets its own palette rather than a lightened copy of the light one.
  // These are deliberately desaturated (53-70% instead of 100%) and kept well
  // below pure white: a fully saturated near-white colour blooms and shimmers
  // against a dark surface. The old magenta also fell to 4.3:1 contrast on a
  // #3a3a3a page; every colour here holds at least 6:1 there. Hues (teal / amber
  // / lavender) are ~135 degrees apart so each line starts on a clearly distinct
  // colour, and none of them appears in the light palette.
  const darkSequence = [
    { start: [111, 211, 199], end: [240, 197, 126] }, // Teal -> Amber
    { start: [240, 197, 126], end: [194, 180, 242] }, // Amber -> Lavender
    { start: [194, 180, 242], end: [111, 211, 199] }, // Lavender -> Teal
  ];

  const MIN_PARAGRAPH_LENGTH = 50;
  const CONTENT_DEBOUNCE_MS = 150;

  let enabled = false;

  /* ---------------------------------------------------------------- *
   * Colour helpers
   * ---------------------------------------------------------------- */

  // Accepts hex and rgb()/rgba(), including the modern space/slash syntax and
  // percentage channels. getComputedStyle only ever yields rgb()/rgba(), but
  // <meta name="theme-color"> is usually written as hex.
  function parseColor(css) {
    if (!css) return null;

    const value = String(css).trim().toLowerCase();
    if (value === 'transparent') return { r: 0, g: 0, b: 0, a: 0 };

    const hexMatch = value.match(/^#([0-9a-f]{3,8})$/);
    if (hexMatch) {
      let digits = hexMatch[1];
      if (digits.length === 3 || digits.length === 4) {
        digits = digits.split('').map((c) => c + c).join('');
      }
      if (digits.length !== 6 && digits.length !== 8) return null;
      return {
        r: parseInt(digits.slice(0, 2), 16),
        g: parseInt(digits.slice(2, 4), 16),
        b: parseInt(digits.slice(4, 6), 16),
        a: digits.length === 8 ? parseInt(digits.slice(6, 8), 16) / 255 : 1,
      };
    }

    const match = value.match(/^rgba?\(([^)]+)\)$/);
    if (!match) return null;

    const parts = match[1].split(/[,\s/]+/).filter(Boolean);
    if (parts.length < 3) return null;

    const channel = (raw) => {
      const n = parseFloat(raw);
      if (Number.isNaN(n)) return null;
      return raw.endsWith('%') ? (n / 100) * 255 : n;
    };

    const r = channel(parts[0]);
    const g = channel(parts[1]);
    const b = channel(parts[2]);
    if (r === null || g === null || b === null) return null;

    let a = 1;
    if (parts.length > 3) {
      const raw = parts[3];
      const n = parseFloat(raw);
      if (!Number.isNaN(n)) a = raw.endsWith('%') ? n / 100 : n;
    }

    return { r, g, b, a: Math.min(1, Math.max(0, a)) };
  }

  function perceivedBrightness(color) {
    return (0.299 * color.r + 0.587 * color.g + 0.114 * color.b) / 255;
  }

  // Walk up from the element compositing every painted background layer until we
  // hit a fully opaque one.
  //
  // Returning on the first background found and ignoring alpha is what broke the
  // original version: a 3% white tint on a dark page counted as solid white and a
  // 5% black tint on a light page counted as solid black. It also never
  // composited, so a translucent overlay hid the real page colour underneath.
  //
  // `cache` makes this cheap across a whole pass: every node on the chain keeps
  // its resolved colour, so sibling paragraphs that share ancestors (the common
  // case) resolve from the first node they have in common instead of re-walking
  // and re-compositing the same background over and over.
  function getEffectiveBackground(element, cache) {
    const chain = [];
    let sawBackgroundImage = false;
    let color = null;
    let opaqueBaseFound = false;

    for (let node = element; node && node.nodeType === 1; node = node.parentElement) {
      const cached = cache && cache.get(node);
      if (cached) {
        color = cached.color;
        opaqueBaseFound = cached.opaqueBaseFound;
        sawBackgroundImage = sawBackgroundImage || cached.sawBackgroundImage;
        break;
      }

      const style = window.getComputedStyle(node);
      if (style.backgroundImage && style.backgroundImage !== 'none') {
        sawBackgroundImage = true;
      }

      const layer = parseColor(style.backgroundColor);
      if (layer && layer.a > 0) {
        chain.push({ node, layer });
        if (layer.a >= 1) {
          color = layer;
          opaqueBaseFound = true;
          break;
        }
      } else {
        chain.push({ node, layer: null });
      }
    }

    // Nothing opaque anywhere: fall back to the browser's default white canvas,
    // which is only a guess, so callers are told it is one.
    if (!color) color = { r: 255, g: 255, b: 255, a: 1 };

    // Paint the collected translucent layers on, bottom up, caching each node.
    for (let i = chain.length - 1; i >= 0; i--) {
      const { node, layer } = chain[i];
      if (layer && layer.a < 1) {
        color = {
          r: layer.r * layer.a + color.r * (1 - layer.a),
          g: layer.g * layer.a + color.g * (1 - layer.a),
          b: layer.b * layer.a + color.b * (1 - layer.a),
          a: 1,
        };
      }
      if (cache) cache.set(node, { color, opaqueBaseFound, sawBackgroundImage });
    }

    return { color, opaqueBaseFound, sawBackgroundImage, layerCount: chain.length };
  }

  // An explicit `color-scheme` declaration is the author telling us the page's
  // intended scheme. "light dark" means "follow the OS", so it is not decisive.
  function colorSchemeHint() {
    const root = document.documentElement;
    if (!root) return null;

    const scheme = window.getComputedStyle(root).colorScheme;
    if (!scheme) return null;

    const value = String(scheme).toLowerCase();
    if (!value.includes('light') && !value.includes('dark')) return null;

    const hasDark = value.includes('dark');
    const hasLight = value.includes('light');
    if (hasDark && !hasLight) return true;
    if (hasLight && !hasDark) return false;
    return null;
  }

  // <meta name="theme-color"> is the colour the site asks the browser chrome to
  // use, so it tracks the site's own theme. Honour any media query on it.
  function themeColorMetaHint() {
    const metas = document.querySelectorAll('meta[name="theme-color"]');
    if (!metas.length) return null;

    const matching = [];
    for (const meta of metas) {
      const media = meta.getAttribute('media');
      if (!media) {
        matching.push(meta);
        continue;
      }
      try {
        if (window.matchMedia(media).matches) matching.push(meta);
      } catch (error) {
        // Ignore an unparsable media query.
      }
    }

    const chosen = (matching.length ? matching : metas)[metas.length - 1];
    const color = parseColor(chosen.getAttribute('content'));
    if (!color || color.a === 0) return null;

    return perceivedBrightness(color) < 0.5;
  }

  // When nothing opaque is painted, the page's own text colour is a better clue
  // than the OS setting: a site's in-app theme is frequently the opposite of the
  // operating system's.
  function textColorHintsDark(element) {
    const text = parseColor(window.getComputedStyle(element).color);
    if (!text || text.a === 0) return null;

    const brightness = perceivedBrightness(text);
    if (brightness > 0.6) return true;  // light text implies a dark background
    if (brightness < 0.4) return false; // dark text implies a light background
    return null;
  }

  function prefersDark() {
    return !!(window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches);
  }

  function isDarkBackground(element, cache) {
    const background = getEffectiveBackground(element, cache);

    // What is actually painted behind the text beats every heuristic.
    if (background.opaqueBaseFound) {
      return perceivedBrightness(background.color) < 0.5;
    }

    const scheme = colorSchemeHint();
    if (scheme !== null) return scheme;

    const hint = textColorHintsDark(element);
    if (hint !== null) return hint;

    const meta = themeColorMetaHint();
    if (meta !== null) return meta;

    // Nothing painted anywhere and nothing else to go on.
    if (background.layerCount === 0) return prefersDark();

    // Translucent layers over an assumed white canvas.
    return perceivedBrightness(background.color) < 0.5;
  }

  function getSequence(element, cache) {
    return isDarkBackground(element, cache) ? darkSequence : lightSequence;
  }

  function interpolateColor(color1, color2, factor) {
    const result = color1.map((c, i) => Math.round(c + factor * (color2[i] - c)));
    return `rgb(${result[0]}, ${result[1]}, ${result[2]})`;
  }

  /* ---------------------------------------------------------------- *
   * Applying / restoring the effect
   *
   * Everything below is deliberately split into read-only and write-only
   * phases. Reading layout (getBoundingClientRect) invalidates nothing, but any
   * write in between forces the browser to lay the whole document out again --
   * so doing "write, measure, write" per paragraph costs one full layout per
   * paragraph. Batching the phases turns that into roughly one layout per pass,
   * which is what makes toggling feel instant on long pages.
   *
   * Wrapping only touches *text nodes*. Rebuilding an element from its innerText
   * (which is what this used to do) destroys every nested element: on a typical
   * article page that silently deleted hundreds of <img>, <a> and nested <ul>/
   * <li>, and broke the page's own scripts. Descendant elements are now left
   * completely alone, so links, images and lists survive intact.
   * ---------------------------------------------------------------- */

  // Text inside these is never touched.
  const SKIP_TAGS = new Set([
    'SCRIPT', 'STYLE', 'NOSCRIPT', 'TEXTAREA', 'SELECT', 'OPTION', 'INPUT',
    'BUTTON', 'SVG', 'CANVAS', 'IFRAME', 'OBJECT', 'EMBED', 'VIDEO', 'AUDIO',
  ]);

  const wrappedElements = new Set();     // elements whose text nodes we wrapped
  const appliedSequence = new WeakMap(); // element -> the palette it currently has
  const wordSpans = new WeakMap();       // element -> the word spans we created
  const ourSpans = new WeakSet();        // every span we made, so we never re-wrap one

  // Live regions are owned and updated incrementally by the page. Replacing
  // their text nodes detaches the nodes the renderer is still writing to, which
  // can make streamed responses stop or revert to an earlier partial message.
  const LIVE_REGION_SELECTOR = '[aria-live]:not([aria-live="off"]), [aria-busy="true"]';

  function collectWrappableTextNodes(root) {
    const nodes = [];

    const visit = (parent) => {
      for (let child = parent.firstChild; child; child = child.nextSibling) {
        if (child.nodeType === 3) {
          // Skip whitespace-only nodes and text already sitting inside our spans.
          if (child.nodeValue && child.nodeValue.trim() && !ourSpans.has(child.parentNode)) {
            nodes.push(child);
          }
        } else if (child.nodeType === 1) {
          if (ourSpans.has(child)) continue;
          if (SKIP_TAGS.has(child.tagName) || child.isContentEditable) continue;
          if (child.matches(LIVE_REGION_SELECTOR)) continue;
          visit(child);
        }
      }
    };

    visit(root);
    return nodes;
  }

  // Wrap the words of every text node in `el`, leaving element nodes untouched.
  // Returns null when there is nothing to wrap, which is how a nested <li> that
  // an ancestor already covered reports itself as done.
  function ensureWrapped(el) {
    if (el.closest(LIVE_REGION_SELECTOR)) return null;

    const existing = wordSpans.get(el);
    if (existing && existing.length && existing[0].isConnected && el.contains(existing[0])) {
      return existing;
    }

    const textNodes = collectWrappableTextNodes(el);
    if (!textNodes.length) return null;

    const spans = [];
    for (const textNode of textNodes) {
      const parent = textNode.parentNode;
      if (!parent) continue;

      const fragment = document.createDocumentFragment();
      for (const word of textNode.nodeValue.split(/(\s+)/)) {
        if (!word) continue;

        if (!word.trim()) {
          fragment.appendChild(document.createTextNode(word));
          continue;
        }

        const span = document.createElement('span');
        // textContent, not innerText: the innerText setter reparses and re-lays
        // out on every assignment, and this runs once per word.
        span.textContent = word;
        ourSpans.add(span);
        fragment.appendChild(span);
        spans.push(span);
      }

      parent.replaceChild(fragment, textNode);
    }

    if (!spans.length) return null;
    wordSpans.set(el, spans);
    return spans;
  }

  function groupIntoLines(spans) {
    const lines = [];
    let currentLine = [];
    let lastTop = -1;

    for (const span of spans) {
      const top = span.getBoundingClientRect().top;
      if (top > lastTop && lastTop !== -1) {
        lines.push(currentLine);
        currentLine = [];
      }
      currentLine.push(span);
      lastTop = top;
    }
    if (currentLine.length) lines.push(currentLine);
    return lines;
  }

  // Colour a prepared line.
  //
  // The original wrapped every character in its own <span> with an inline colour,
  // which on a long page means tens of thousands of extra elements and inline
  // styles to resolve, style and paint. Instead each *word* gets a linear gradient
  // running from the colour of its first character to the colour of its last, and
  // the gradient is clipped to the glyphs. Because the ramp within a line is
  // linear, a per-word gradient reproduces the per-character result exactly, and
  // the gap between two words is a space -- which has no glyphs to colour, so
  // nothing is lost there either.
  //
  // Net effect: the only elements added to the page are the word spans that were
  // already needed to measure where the lines break.
  function applyGradients(lines, sequence) {
    let cycleIndex = 0;

    for (const line of lines) {
      const gradient = sequence[cycleIndex];

      let totalChars = 0;
      for (const span of line) totalChars += span.textContent.length;

      let charCount = 0;
      for (const span of line) {
        const length = span.textContent.length;
        const firstFactor = totalChars > 1 ? charCount / (totalChars - 1) : 0;
        const lastFactor = totalChars > 1 ? (charCount + length - 1) / (totalChars - 1) : 0;

        const from = interpolateColor(gradient.start, gradient.end, firstFactor);
        const to = interpolateColor(gradient.start, gradient.end, lastFactor);

        // One attribute write rather than five property writes.
        span.style.cssText =
          `background-image:linear-gradient(90deg,${from},${to});` +
          '-webkit-background-clip:text;background-clip:text;' +
          '-webkit-text-fill-color:transparent;color:transparent';

        charCount += length;
      }

      cycleIndex = (cycleIndex + 1) % sequence.length;
    }
  }

  function restoreElement(el) {
    if (!wrappedElements.has(el)) return;

    // Unwrap only our own spans. Replacing innerHTML with an old snapshot would
    // delete text the page added later and recreate elements the page owns.
    const spans = wordSpans.get(el) || [];
    for (const span of spans) {
      const parent = span.parentNode;
      if (!parent) continue;

      while (span.firstChild) parent.insertBefore(span.firstChild, span);
      parent.removeChild(span);
      ourSpans.delete(span);
    }

    wrappedElements.delete(el);
    appliedSequence.delete(el);
    wordSpans.delete(el);
  }

  // Bring the page in line with the current state: re-detect each paragraph and
  // repaint only the ones whose palette actually changed. Safe and cheap to call
  // repeatedly, so a site theme switch does not tear down text that is correct.
  // `force` re-colours everything even when the palette is unchanged, which is
  // what a resize needs since the line breaks have moved.
  function refresh(force) {
    withoutObserving(() => {
      if (!enabled) {
        for (const el of Array.from(wrappedElements)) restoreElement(el);
        return;
      }

      const cache = new WeakMap();

      // Phase 1 - decide. Reads only.
      const work = [];
      for (const el of document.querySelectorAll('p, li')) {
        // textContent needs no layout; innerText would force one per paragraph
        // just to decide whether the paragraph is worth touching.
        if (el.textContent.length <= MIN_PARAGRAPH_LENGTH) continue;

        const sequence = getSequence(el, cache);
        const wrapped = wrappedElements.has(el);
        if (!force && wrapped && appliedSequence.get(el) === sequence && wordSpans.has(el)) continue;

        work.push({ el, sequence });
      }

      // Phase 2 - wrap the words. Writes only.
      const pending = [];
      for (const item of work) {
        const spans = ensureWrapped(item.el);
        if (!spans) continue; // live region, or an ancestor already covers this element
        wrappedElements.add(item.el);

        item.spans = spans;
        pending.push(item);
      }
      if (!pending.length) return;

      // Phase 3 - measure line breaks. Reads only, so this costs one layout.
      for (const item of pending) item.lines = groupIntoLines(item.spans);

      // Phase 4 - hang a gradient on each word. Writes only.
      for (const item of pending) {
        applyGradients(item.lines, item.sequence);
        appliedSequence.set(item.el, item.sequence);
      }
    });
  }

  function setEnabled(value) {
    enabled = !!value;
    refresh();
  }

  /* ---------------------------------------------------------------- *
   * Live updates
   * ---------------------------------------------------------------- */

  let contentObserver = null;
  let themeObserver = null;
  let selfMutation = false;
  let refreshTimer = null;
  let themeCheckQueued = false;
  let themeCheckFrame = false;
  let lastThemeSignature = null;

  // Run DOM work with the observers muted, then discard the records our own
  // edits queued, so re-rendering text can never re-trigger the observers.
  function withoutObserving(work) {
    selfMutation = true;
    try {
      work();
    } finally {
      selfMutation = false;
      if (contentObserver) contentObserver.takeRecords();
      if (themeObserver) themeObserver.takeRecords();
    }
  }

  function scheduleRefresh() {
    if (refreshTimer !== null) return;
    refreshTimer = window.setTimeout(() => {
      refreshTimer = null;
      refresh();
    }, CONTENT_DEBOUNCE_MS);
  }

  // A cheap summary of everything page-wide detection looks at. Comparing it lets
  // us ignore attribute churn (scroll classes and so on) that cannot possibly
  // have changed the theme, which is what makes watching every attribute on
  // <html>/<body> affordable.
  function documentThemeSignature() {
    const body = document.body || document.documentElement;
    const background = getEffectiveBackground(body);
    const text = parseColor(window.getComputedStyle(body).color);
    const scheme = colorSchemeHint();
    const meta = themeColorMetaHint();
    const flag = (value) => (value === null ? 'n' : value ? 'd' : 'l');

    return [
      background.opaqueBaseFound ? 1 : 0,
      Math.round(background.color.r),
      Math.round(background.color.g),
      Math.round(background.color.b),
      background.sawBackgroundImage ? 1 : 0,
      flag(scheme),
      flag(meta),
      text ? perceivedBrightness(text).toFixed(2) : 'x',
      prefersDark() ? 1 : 0,
    ].join('|');
  }

  function checkTheme() {
    if (!enabled) return;

    const signature = documentThemeSignature();
    if (signature === lastThemeSignature) return;

    lastThemeSignature = signature;
    refresh();
  }

  // Repaint on the spot rather than after a debounce: the mutation has already
  // landed, so forcing a style recalc here sees the site's new theme. The
  // follow-up frame catches sites that switch in several steps.
  function onThemeMaybeChanged() {
    if (!enabled) return;

    if (!themeCheckQueued) {
      themeCheckQueued = true;
      queueMicrotask(() => {
        themeCheckQueued = false;
        checkTheme();
      });
    }

    if (!themeCheckFrame) {
      themeCheckFrame = true;
      requestAnimationFrame(() => {
        themeCheckFrame = false;
        checkTheme();
      });
    }
  }

  // Single-page navigation and infinite scroll add <p>/<li> long after load.
  function startContentObserver() {
    contentObserver = new MutationObserver((records) => {
      if (selfMutation || !enabled) return;

      for (const record of records) {
        for (const node of record.addedNodes) {
          if (node.nodeType !== 1) continue;

          // Swapping a stylesheet is another way sites change theme.
          if (node.tagName === 'STYLE' || node.tagName === 'LINK') {
            onThemeMaybeChanged();
            continue;
          }

          if (node.matches('p, li') || node.querySelector('p, li')) {
            scheduleRefresh();
          }
        }
      }
    });

    contentObserver.observe(document.documentElement, { childList: true, subtree: true });
  }

  // Many sites carry their own light/dark switch, which surfaces as an attribute
  // change on <html> or <body>. Deliberately no attributeFilter: sites use
  // arbitrary hooks (<html dark> on YouTube, data-color-mode on GitHub, ...), and
  // watching just these two elements keeps it cheap. The signature check above
  // discards anything that did not actually change the theme.
  function startThemeObserver() {
    themeObserver = new MutationObserver(() => {
      if (selfMutation) return;
      onThemeMaybeChanged();
    });

    themeObserver.observe(document.documentElement, { attributes: true });
    if (document.body) themeObserver.observe(document.body, { attributes: true });

    lastThemeSignature = documentThemeSignature();
  }

  function startColorSchemeListener() {
    if (!window.matchMedia) return;

    const query = window.matchMedia('(prefers-color-scheme: dark)');
    const onChange = () => onThemeMaybeChanged();

    if (query.addEventListener) query.addEventListener('change', onChange);
    else if (query.addListener) query.addListener(onChange);
  }

  // A resize re-flows the text, so the line breaks the gradients were measured
  // against are stale. Re-measure once the user stops dragging.
  function startResizeListener() {
    let resizeTimer = null;
    window.addEventListener('resize', () => {
      if (!enabled || resizeTimer !== null) return;
      resizeTimer = window.setTimeout(() => {
        resizeTimer = null;
        refresh(true);
      }, 200);
    });
  }

  /* ---------------------------------------------------------------- *
   * Wiring
   * ---------------------------------------------------------------- */

  chrome.storage.sync.get(['enabled'], (result) => {
    enabled = !!result.enabled;
    refresh();
  });

  chrome.runtime.onMessage.addListener((request) => {
    if (!request || request.action !== 'toggle') return;
    setEnabled(request.enabled);
  });

  // React to storage directly as well, so the page still updates when the popup's
  // message never arrives.
  chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== 'sync' || !changes.enabled) return;
    enabled = !!changes.enabled.newValue;
    refresh();
  });

  startContentObserver();
  startThemeObserver();
  startColorSchemeListener();
  startResizeListener();

  // Hook for the popup's injection probe and for the test harness.
  window.__gradientReader = {
    isDarkBackground,
    getSequence,
    refresh,
    setEnabled,
    getState: () => ({ enabled }),
  };
})();
