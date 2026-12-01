// Sends the pull request in the active tab to the rex-review native messaging host, which opens it
// in Rex. The badge shows progress, and the button's tooltip shows the outcome.

const HOST = "io.github.ecdobry.rex_review";
const PULL = /^https:\/\/github\.com\/([^/]+)\/([^/]+)\/pull\/(\d+)(?:[/?#]|$)/;
const RED = "#c62828";
const GREY = "#616161";

async function show(tabId, badge, title, color = GREY) {
  await chrome.action.setBadgeBackgroundColor({ tabId, color });
  await chrome.action.setBadgeText({ tabId, text: badge });
  await chrome.action.setTitle({ tabId, title });
}

// Sends one message to the host and resolves with its reply. Chrome stops a service worker when one
// sendNativeMessage call runs longer than 5 minutes, and a checkout in a big repository can take
// longer. An open native port keeps the worker alive instead.
function ask(message) {
  return new Promise((resolve) => {
    const port = chrome.runtime.connectNative(HOST);
    let replied = false;

    port.onMessage.addListener((reply) => {
      replied = true;
      port.disconnect();
      resolve(reply);
    });
    port.onDisconnect.addListener(() => {
      if (!replied) {
        const why = chrome.runtime.lastError?.message ?? "it exited without a reply";

        resolve({ ok: false, error: `Chrome couldn't run ${HOST}: ${why}` });
      }
    });
    port.postMessage(message);
  });
}

async function review(tab) {
  const match = PULL.exec(tab.url ?? "");

  if (match === null) {
    await show(tab.id, "!", "This tab isn't a GitHub pull request.", RED);
    return;
  }

  const [, owner, repo, number] = match;
  const name = `${owner}/${repo}#${number}`;

  await show(tab.id, "…", `Opening ${name} in Rex…`);

  const reply = await ask({ owner, repo, number: Number(number) });

  if (!reply.ok) {
    await show(tab.id, "!", `Opening ${name} failed: ${reply.error}`, RED);
    return;
  }

  const warning = reply.result.warning ? `\n${reply.result.warning}` : "";

  await show(tab.id, warning ? "!" : "", `Opened ${name} in Rex.${warning}`);
}

chrome.action.onClicked.addListener(review);
