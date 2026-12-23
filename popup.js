document.addEventListener('DOMContentLoaded', () => {
  const toggle = document.getElementById('toggle');
  const status = document.getElementById('status');
  const hint = document.getElementById('hint');

  // Load current state
  chrome.storage.sync.get(['enabled'], (result) => {
    const isEnabled = !!result.enabled;
    toggle.checked = isEnabled;
    updateUI(isEnabled);
  });

  // The manual theme choice is gone -- the palette now always follows the site.
  // Drop the stale key so it cannot confuse a future version.
  chrome.storage.sync.remove('theme');

  // Handle toggle
  toggle.addEventListener('change', () => {
    const isEnabled = toggle.checked;
    chrome.storage.sync.set({ enabled: isEnabled }, () => {
      updateUI(isEnabled);
      notifyContentScript();
    });
  });

  function setHint(message) {
    if (hint) hint.textContent = message || '';
  }

  function updateUI(isEnabled) {
    status.textContent = isEnabled ? 'On' : 'Off';
  }

  // Pages that were already open when the extension loaded (or reloaded) have no
  // content script listening, which is what used to force a manual page reload.
  // Inject it on demand instead: the script's own init reads storage and applies
  // the current setting.
  async function ensureContentScript(tabId) {
    try {
      const [probe] = await chrome.scripting.executeScript({
        target: { tabId },
        func: () => !!window.__gradientReaderInjected,
      });
      if (probe && probe.result) return true;

      await chrome.scripting.executeScript({
        target: { tabId },
        files: ['content.js'],
      });
      return true;
    } catch (error) {
      return false;
    }
  }

  async function notifyContentScript() {
    try {
      const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
      if (!tab || tab.id === undefined) {
        setHint('No active tab to update.');
        return;
      }

      if (!(await ensureContentScript(tab.id))) {
        setHint('This page cannot be modified.');
        return;
      }

      const { enabled } = await chrome.storage.sync.get(['enabled']);
      try {
        await chrome.tabs.sendMessage(tab.id, { action: "toggle", enabled: !!enabled });
      } catch (error) {
        // The content script also listens to storage, so the change still lands.
      }
      setHint('');
    } catch (error) {
      setHint('Could not reach this page.');
    }
  }
});
