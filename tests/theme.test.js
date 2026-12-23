const test = require('node:test');
const assert = require('node:assert/strict');
const { loadExtension } = require('./helpers');

const longText = 'This paragraph contains enough words to exercise the reading gradient and theme detection.';

test('opaque backgrounds take precedence and shared ancestor caches are reused', (t) => {
  const harness = loadExtension(
    t,
    `<div style="background-color: rgb(10, 10, 10); background-image: url('bg.png')"><p id="first">${longText}</p><p id="second">${longText}</p></div>`
  );
  const cache = new WeakMap();
  const first = harness.document.getElementById('first');
  const second = harness.document.getElementById('second');

  assert.equal(harness.window.__gradientReader.isDarkBackground(first, cache), true);
  assert.equal(harness.window.__gradientReader.isDarkBackground(second, cache), true);
});

test('color scheme hints handle dark, light, mixed, and unknown values', async (t) => {
  const cases = [
    ['dark', true],
    ['light', false],
    ['light dark', false],
    ['none', false],
  ];

  for (const [colorScheme, expected] of cases) {
    await t.test(colorScheme, (t) => {
      const harness = loadExtension(t, `<p id="response" style="color: rgb(128, 128, 128)">${longText}</p>`, { colorScheme });
      const paragraph = harness.document.getElementById('response');
      assert.equal(harness.window.__gradientReader.isDarkBackground(paragraph), expected);
    });
  }
});

test('text colour is a fallback when the background is not opaque', async (t) => {
  const cases = [
    ['rgb(255, 255, 255)', true],
    ['rgb(0, 0, 0)', false],
    ['rgb(128, 128, 128)', false],
    ['transparent', false],
  ];

  for (const [color, expected] of cases) {
    await t.test(color, (t) => {
      const harness = loadExtension(t, `<p id="response" style="color: ${color}">${longText}</p>`);
      const paragraph = harness.document.getElementById('response');
      assert.equal(harness.window.__gradientReader.isDarkBackground(paragraph), expected);
    });
  }
});

test('theme-color metadata accepts supported colour syntax and rejects invalid values', async (t) => {
  const cases = [
    ['#000', true],
    ['#ffff', false],
    ['#000000', true],
    ['#ffffffff', false],
    ['#0000', false],
    ['#12345', false],
    ['rgb(100% 0% 0% / 50%)', true],
    ['rgba(255, 255, 255, 0.5)', false],
    ['rgba(0, 0, 0, 2)', true],
    ['rgba(255, 255, 255, -1)', false],
    ['rgb(1, 2)', false],
    ['rgb(foo, 2, 3)', false],
    ['rgba(0, 0, 0, nope)', true],
    ['not-a-color', false],
    ['transparent', false],
    [null, false],
  ];

  for (const [content, expected] of cases) {
    await t.test(String(content), (t) => {
      const contentAttribute = content === null ? '' : ` content="${content}"`;
      const harness = loadExtension(
        t,
        `<p id="response" style="color: rgb(128, 128, 128)">${longText}</p>`,
        { headHtml: `<meta name="theme-color"${contentAttribute}>` }
      );
      const paragraph = harness.document.getElementById('response');
      assert.equal(harness.window.__gradientReader.isDarkBackground(paragraph), expected);
    });
  }
});

test('theme-color media queries support matches, fallbacks, and invalid queries', async (t) => {
  await t.test('matching media', (t) => {
    const harness = loadExtension(
      t,
      `<p id="response" style="color: rgb(128, 128, 128)">${longText}</p>`,
      {
        headHtml: '<meta name="theme-color" media="(min-width: 1px)" content="#000">',
        mediaMatches: { '(min-width: 1px)': true },
      }
    );
    assert.equal(harness.window.__gradientReader.isDarkBackground(harness.document.getElementById('response')), true);
  });

  await t.test('non-matching media falls back to the available metadata', (t) => {
    const harness = loadExtension(
      t,
      `<p id="response" style="color: rgb(128, 128, 128)">${longText}</p>`,
      { headHtml: '<meta name="theme-color" media="(min-width: 1px)" content="#000">' }
    );
    assert.equal(harness.window.__gradientReader.isDarkBackground(harness.document.getElementById('response')), true);
  });

  await t.test('invalid media is ignored', (t) => {
    const harness = loadExtension(
      t,
      `<p id="response" style="color: rgb(128, 128, 128)">${longText}</p>`,
      {
        headHtml: '<meta name="theme-color" media="bad-query" content="#000">',
        matchMedia: (query) => {
          if (query === 'bad-query') throw new Error('Invalid media query');
          return { matches: false, addEventListener() {}, removeEventListener() {} };
        },
      }
    );
    assert.equal(harness.window.__gradientReader.isDarkBackground(harness.document.getElementById('response')), true);
  });
});

test('line measurement handles multiple lines and a single-character span', async (t) => {
  await t.test('multiple lines', (t) => {
    const harness = loadExtension(t, `<p>${longText}</p>`, {
      lineTopForWord: (word) => (word === 'gradient' ? 10 : word === 'detection' ? 20 : 0),
    });
    harness.setEnabled(true);
    const spans = [...harness.document.querySelectorAll('p span')];
    assert.ok(spans.length > 2);
    assert.notEqual(spans[0].style.backgroundImage, spans[spans.length - 1].style.backgroundImage);
  });

  await t.test('single character', (t) => {
    const original = `a${' '.repeat(60)}`;
    const harness = loadExtension(t, `<p id="response">${original}</p>`);
    harness.setEnabled(true);
    const paragraph = harness.document.getElementById('response');
    assert.equal(paragraph.querySelectorAll('span').length, 1);
    assert.equal(paragraph.textContent, original);
  });
});

test('unsafe and nested live elements are left untouched', (t) => {
  const harness = loadExtension(
    t,
    `<p id="response">${longText}<script>window.__scriptText = true;</script><button id="button">Button text that must not change</button><span id="editable" contenteditable="true">Editable text that must not change</span><span id="live" aria-live="polite">Live text that must not change</span></p>`
  );
  // jsdom does not implement the native isContentEditable getter.
  Object.defineProperty(harness.document.getElementById('editable'), 'isContentEditable', { value: true });
  harness.setEnabled(true);

  for (const id of ['button', 'editable', 'live']) {
    const element = harness.document.getElementById(id);
    assert.equal(element.querySelector('span'), null, id);
    assert.equal(element.style.backgroundImage, '', id);
  }
});

test('nested list items are restored without duplicating or losing text', (t) => {
  const harness = loadExtension(
    t,
    `<ul><li id="outer">${longText}<ul><li id="inner">This nested list item also contains enough text to be considered for wrapping.</li></ul></li></ul>`
  );
  const outer = harness.document.getElementById('outer');
  const original = outer.textContent;

  harness.setEnabled(true);
  assert.ok(outer.querySelector('span'));
  harness.setEnabled(false);
  assert.equal(outer.textContent, original);
  assert.equal(outer.querySelector('span'), null);
});

test('the extension can start enabled and responds to messages and storage changes', (t) => {
  const harness = loadExtension(t, `<p id="response">${longText}</p>`, { enabled: true });
  const paragraph = harness.document.getElementById('response');
  assert.ok(paragraph.querySelector('span'));

  harness.emitMessage(null);
  harness.emitMessage({ action: 'other' });
  harness.emitMessage({ action: 'toggle', enabled: false });
  assert.equal(harness.window.__gradientReader.getState().enabled, false);
  assert.equal(paragraph.querySelector('span'), null);

  harness.emitStorageChange({}, 'local');
  harness.emitStorageChange({ enabled: { newValue: true } }, 'local');
  assert.equal(harness.window.__gradientReader.getState().enabled, false);

  harness.emitStorageChange({ enabled: { newValue: true } });
  assert.equal(harness.window.__gradientReader.getState().enabled, true);
  assert.ok(paragraph.querySelector('span'));

  harness.emitStorageChange({ enabled: { newValue: false } });
  assert.equal(harness.window.__gradientReader.getState().enabled, false);
  assert.equal(paragraph.querySelector('span'), null);
});

test('missing and legacy matchMedia implementations are supported', async (t) => {
  await t.test('missing matchMedia', (t) => {
    const harness = loadExtension(t, `<p id="response">${longText}</p>`, { noMatchMedia: true });
    harness.setEnabled(true);
    assert.ok(harness.document.getElementById('response').querySelector('span'));
  });

  await t.test('legacy media listener', async (t) => {
    const harness = loadExtension(t, `<p id="response">${longText}</p>`, {
      enabled: true,
      legacyMedia: true,
    });
    harness.setPrefersDark(true);
    harness.emitMediaChange('(prefers-color-scheme: dark)');
    await harness.flush(10);
    assert.equal(harness.window.__gradientReader.getState().enabled, true);
  });
});
