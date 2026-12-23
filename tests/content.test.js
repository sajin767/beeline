const test = require('node:test');
const assert = require('node:assert/strict');
const { loadExtension } = require('./helpers');

test('static paragraphs still receive and lose the gradient cleanly', (t) => {
  const original = 'This is a static paragraph with enough words for the extension to apply its reading gradient.';
  const harness = loadExtension(t, `<p id="response">${original}</p>`);
  const paragraph = harness.document.getElementById('response');

  harness.setEnabled(true);
  assert.ok(paragraph.querySelector('span'));
  assert.equal(paragraph.textContent, original);

  harness.setEnabled(false);
  assert.equal(paragraph.textContent, original);
  assert.equal(paragraph.querySelector('span'), null);
});

test('a live renderer can update its original text node without losing the new response', (t) => {
  const partial = 'Dataproc existing Spark and Hadoop jobs are mostly batch (it';
  const complete = 'Dataproc existing Spark and Hadoop jobs are mostly batch (it can do Spark streaming too), but the exam treats it as the run our existing Spark code answer.';
  const harness = loadExtension(t, `<div aria-live="polite"><p id="response">${partial}</p></div>`);
  const paragraph = harness.document.getElementById('response');
  const rendererTextNode = paragraph.firstChild;

  harness.setEnabled(true);
  rendererTextNode.nodeValue = complete;

  assert.equal(paragraph.textContent, complete);
  assert.equal(rendererTextNode.parentNode, paragraph);
});

test('disabling after new text arrives preserves the latest response', (t) => {
  const original = 'This is a streaming paragraph with enough initial words for the extension to wrap.';
  const appended = ' These additional tokens arrived after the extension wrapped the paragraph.';
  const harness = loadExtension(t, `<p id="response">${original}</p>`);
  const paragraph = harness.document.getElementById('response');

  harness.setEnabled(true);
  paragraph.appendChild(harness.document.createTextNode(appended));
  harness.setEnabled(false);

  assert.equal(paragraph.textContent, original + appended);
});

test('restoring does not replace elements owned by the page', (t) => {
  const harness = loadExtension(
    t,
    '<p id="response">This paragraph has enough text and contains <a id="link" href="/details">a page-owned link</a> that must survive.</p>'
  );
  const paragraph = harness.document.getElementById('response');
  const link = harness.document.getElementById('link');

  harness.setEnabled(true);
  harness.setEnabled(false);

  assert.equal(harness.document.getElementById('link'), link);
});
