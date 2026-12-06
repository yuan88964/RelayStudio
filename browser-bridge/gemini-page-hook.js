(() => {
  "use strict";
  if (location.hostname !== "gemini.google.com" || window.__RELAYSTUDIO_GEMINI_PAGE_HOOK_INSTALLED__) return;
  window.__RELAYSTUDIO_GEMINI_PAGE_HOOK_INSTALLED__ = true;

  function isGeminiGenerateRequest(url, method, body) {
    if (String(method).toUpperCase() !== "POST") return false;
    try {
      const parsed = new URL(url, location.href);
      return parsed.origin === location.origin && parsed.pathname.includes("StreamGenerate");
    } catch {
      return false;
    }
  }

  let activeStreamCount = 0;
  let acceptedPostSeq = 0;
  let completedTurnSeq = 0;

  function begin() {
    const ds = document.documentElement.dataset;
    const id = ds.relayDispatchId;
    const status = value => {
      if (id && ds.relayDispatchId === id) ds.relayDispatchStatus = value;
    };
    activeStreamCount++;
    ds.relaySseActive = "1";
    delete ds.relayTurnIncomplete;
    delete ds.relayStreamIncomplete;
    status("inflight");
    let accepted = false;
    let finished = false;
    return {
      accept() {
        if (accepted || finished) return;
        accepted = true;
        ds.relayAcceptedPostSeq = String(++acceptedPostSeq);
        status("accepted");
      },
      fail() {
        ds.relayTurnIncomplete = ds.relayStreamIncomplete = "1";
        status("failed");
      },
      finish(ok) {
        if (finished) return;
        finished = true;
        ds.relaySseActive = --activeStreamCount ? "1" : "0";
        if (ok) {
          ds.relayTurnSeq = String(++completedTurnSeq);
          ds.relayLastTurnDoneAt = String(Date.now());
        } else if (ok === false) this.fail();
      },
    };
  }

  async function observeResponse(response, turn) {
    if (!response || !response.ok) {
      turn.finish(false);
      return;
    }
    turn.accept();
    try {
      const reader = response.clone?.().body?.getReader?.();
      if (!reader) return turn.finish(); // No readable stream: rely on the DOM receipt.
      while (!(await reader.read()).done) { /* discard bytes from the clone */ }
      turn.finish(true);
    } catch {
      turn.finish(false);
    }
  }

  const fetch = window.fetch;
  window.fetch = function (input, init) {
    if (!isGeminiGenerateRequest(input?.url ?? input, init?.method ?? input?.method ?? "GET")) {
      return fetch.apply(this, arguments);
    }
    const turn = begin();
    let request;
    try {
      request = fetch.apply(this, arguments);
    } catch (error) {
      turn.finish(false);
      throw error;
    }
    request.then(response => observeResponse(response, turn), () => turn.finish(false));
    return request;
  };

  const xhr = window.XMLHttpRequest.prototype;
  const open = xhr.open, send = xhr.send;
  const routes = new WeakMap();
  xhr.open = function (method, url) {
    const result = open.apply(this, arguments);
    routes.set(this, isGeminiGenerateRequest(url, method));
    return result;
  };
  xhr.send = function () {
    if (!routes.get(this)) return send.apply(this, arguments);
    const turn = begin();
    const ok = () => this.status >= 200 && this.status < 300;
    const headers = () => {
      if (this.readyState === 2) {
        if (ok()) turn.accept();
        else turn.fail();
      }
    };
    const fail = () => turn.finish(false);
    const end = () => {
      if (ok()) turn.accept();
      turn.finish(ok());
      cleanup();
    };
    const events = { readystatechange: headers, error: fail, abort: fail, timeout: fail, loadend: end };
    const cleanup = () => {
      for (const [name, fn] of Object.entries(events)) this.removeEventListener(name, fn);
    };
    for (const [name, fn] of Object.entries(events)) this.addEventListener(name, fn);
    try {
      return send.apply(this, arguments);
    } catch (error) {
      fail();
      cleanup();
      throw error;
    }
  };
})();
