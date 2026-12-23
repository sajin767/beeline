const path = require('node:path');
const { JSDOM } = require('jsdom');

const extensionPath = path.resolve(__dirname, '../content.js');

function loadExtension(t, bodyHtml, options = {}) {
  const dom = new JSDOM(
    `<!doctype html><html><head>${options.headHtml || ''}</head><body>${bodyHtml}</body></html>`,
    { url: options.url || 'https://example.com/' }
  );
  const { window } = dom;
  const { document } = window;
  const storageListeners = [];
  const messageListeners = [];
  const mediaQueries = [];
  let enabled = !!options.enabled;
  let prefersDark = !!options.prefersDark;

  const matchMedia = (query) => {
    if (options.matchMedia) return options.matchMedia(query);

    const listeners = new Set();
    const state = {
      media: query,
      get matches() {
        if (query === '(prefers-color-scheme: dark)') return prefersDark;
        return !!(options.mediaMatches && options.mediaMatches[query]);
      },
    };

    if (options.legacyMedia) {
      state.addListener = (listener) => listeners.add(listener);
      state.removeListener = (listener) => listeners.delete(listener);
    } else {
      state.addEventListener = (type, listener) => {
        if (type === 'change') listeners.add(listener);
      };
      state.removeEventListener = (type, listener) => {
        if (type === 'change') listeners.delete(listener);
      };
    }

    mediaQueries.push({ query, state, listeners });
    return state;
  };

  window.matchMedia = options.noMatchMedia ? undefined : matchMedia;
  window.requestAnimationFrame = (callback) => window.setTimeout(callback, 0);
  window.cancelAnimationFrame = (handle) => window.clearTimeout(handle);

  const originalGetComputedStyle = window.getComputedStyle.bind(window);
  window.getComputedStyle = (element, pseudoElement) => {
    const style = originalGetComputedStyle(element, pseudoElement);
    if (element !== document.documentElement || options.colorScheme === undefined) return style;

    return new Proxy(style, {
      get(target, property) {
        if (property === 'colorScheme') return options.colorScheme;
        const value = Reflect.get(target, property, target);
        return typeof value === 'function' ? value.bind(target) : value;
      },
    });
  };

  if (options.lineTopForWord) {
    window.HTMLElement.prototype.getBoundingClientRect = function getBoundingClientRect() {
      const top = this.tagName === 'SPAN' ? options.lineTopForWord(this.textContent, this) || 0 : 0;
      return {
        top,
        bottom: top + 10,
        left: 0,
        right: 100,
        width: 100,
        height: 10,
        x: 0,
        y: top,
        toJSON() {},
      };
    };
  }

  const chrome = {
    storage: {
      sync: {
        get: (keys, callback) => callback({ enabled }),
        set: (value, callback) => {
          enabled = !!value.enabled;
          if (callback) callback();
        },
        remove: (key, callback) => {
          if (callback) callback();
        },
      },
      onChanged: {
        addListener: (listener) => storageListeners.push(listener),
      },
    },
    runtime: {
      onMessage: {
        addListener: (listener) => messageListeners.push(listener),
      },
    },
  };

  const globals = {
    window,
    document,
    chrome,
    MutationObserver: window.MutationObserver,
    requestAnimationFrame: window.requestAnimationFrame,
    cancelAnimationFrame: window.cancelAnimationFrame,
  };
  const previousGlobals = new Map();

  for (const [name, value] of Object.entries(globals)) {
    previousGlobals.set(name, Object.getOwnPropertyDescriptor(global, name));
    Object.defineProperty(global, name, { value, configurable: true, writable: true });
  }

  delete require.cache[extensionPath];
  require(extensionPath);

  t.after(() => {
    delete require.cache[extensionPath];
    for (const [name, descriptor] of previousGlobals) {
      if (descriptor) Object.defineProperty(global, name, descriptor);
      else delete global[name];
    }
    dom.window.close();
  });

  return {
    window,
    document,
    mediaQueries,
    setEnabled(value) {
      enabled = !!value;
      window.__gradientReader.setEnabled(enabled);
    },
    setPrefersDark(value) {
      prefersDark = !!value;
    },
    emitMediaChange(query) {
      for (const entry of mediaQueries) {
        if (entry.query !== query) continue;
        for (const listener of entry.listeners) {
          listener({ matches: entry.state.matches, media: query });
        }
      }
    },
    emitMessage(request) {
      for (const listener of messageListeners) listener(request);
    },
    emitStorageChange(changes, area = 'sync') {
      if (changes.enabled) enabled = !!changes.enabled.newValue;
      for (const listener of storageListeners) listener(changes, area);
    },
    flush(milliseconds = 0) {
      return new Promise((resolve) => setTimeout(resolve, milliseconds));
    },
  };
}

module.exports = { loadExtension };
