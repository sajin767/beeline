const test = require('node:test');
const assert = require('node:assert/strict');
const { loadExtension } = require('./helpers');

const longText = 'This dynamically added paragraph contains enough words to verify live mutation and resize handling.';

test('content mutations refresh new paragraphs and ignore unrelated nodes', async (t) => {
  const harness = loadExtension(t, '<main id="content"></main>');
  const main = harness.document.getElementById('content');

  main.appendChild(harness.document.createTextNode('plain text'));
  main.appendChild(harness.document.createElement('div'));
  await harness.flush(200);
  assert.equal(main.querySelector('span'), null);

  harness.setEnabled(true);
  main.appendChild(harness.document.createTextNode('more plain text'));
  main.appendChild(harness.document.createElement('div'));

  const style = harness.document.createElement('style');
  style.textContent = 'body { color: rgb(240, 240, 240); }';
  main.appendChild(style);

  const first = harness.document.createElement('p');
  first.textContent = longText;
  const second = harness.document.createElement('p');
  second.textContent = `${longText} Another paragraph arrives in the same mutation batch.`;
  main.appendChild(first);
  main.appendChild(second);

  await harness.flush(220);
  assert.ok(first.querySelector('span'));
  assert.ok(second.querySelector('span'));
});

test('theme, media, and resize notifications are debounced and refreshed', async (t) => {
  const harness = loadExtension(t, `<p id="response">${longText}</p>`);
  const paragraph = harness.document.getElementById('response');

  harness.window.dispatchEvent(new harness.window.Event('resize'));
  harness.document.body.setAttribute('data-theme', 'unchanged');
  await harness.flush(10);

  harness.setEnabled(true);
  harness.document.body.setAttribute('data-theme', 'one');
  harness.document.body.setAttribute('data-theme', 'two');
  harness.document.body.style.backgroundColor = 'rgb(20, 20, 20)';
  harness.setPrefersDark(true);
  harness.emitMediaChange('(prefers-color-scheme: dark)');
  await harness.flush(20);

  harness.window.dispatchEvent(new harness.window.Event('resize'));
  harness.window.dispatchEvent(new harness.window.Event('resize'));
  await harness.flush(230);

  assert.ok(paragraph.querySelector('span'));
  assert.equal(harness.window.__gradientReader.getState().enabled, true);
});
