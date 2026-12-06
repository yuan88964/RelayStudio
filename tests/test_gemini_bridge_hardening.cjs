const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { parse, HTMLElement, TextNode } = require('../ui-src/node_modules/node-html-parser');
const source = file => fs.readFileSync(path.join(__dirname, '../browser-bridge', file), 'utf8');
const later = () => new Promise(resolve => setImmediate(resolve));

async function network() {
  const url = 'https://gemini.google.com/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate';
  const ds = { relayDispatchId: 'msg_test' };
  let fetchArgs, result;
  class Xhr extends EventTarget {
    open(...args) { this.openArgs = args; }
    send(...args) { this.sendArgs = args; }
    headers(status) { this.readyState = 2; this.status = status; this.dispatchEvent(new Event('readystatechange')); }
    fire(name) { this.dispatchEvent(new Event(name)); }
  }
  const orig = (...args) => { fetchArgs = args; return result; };
  const win = { fetch: orig, XMLHttpRequest: Xhr };
  const ctx = vm.createContext({ window: win, URL, location: new URL('https://claude.ai/'), document: { documentElement: { dataset: ds } } });
  const hook = source('gemini-page-hook.js');
  vm.runInContext(hook, ctx);
  assert.equal(win.fetch, orig);
  ctx.location = new URL(url);
  vm.runInContext(hook, ctx);
  const wrapped = win.fetch;
  vm.runInContext(hook, ctx);
  assert.equal(wrapped, win.fetch);
  const post = Object.freeze({ method: 'POST', headers: Object.freeze({ 'x-test': 'unchanged' }), body: 'f.req=original' });
  result = Promise.resolve(new Response('pass'));
  for (const [input, init] of [[url, {method:'GET'}], ['/telemetry', post], ['https://elsewhere.test/StreamGenerate', post]]) {
    assert.equal(win.fetch(input, init), result);
    assert.equal(fetchArgs[1], init);
    assert.equal(ds.relaySseActive, undefined);
  }
  let controller;
  const response = new Response(new ReadableStream({start(c) { controller = c; }}));
  result = Promise.resolve(response);
  const req = win.fetch(url, post);
  assert.equal(ds.relaySseActive, '1');
  assert.equal(ds.relayDispatchStatus, 'inflight');
  assert.equal(fetchArgs[0], url);
  assert.equal(fetchArgs[1], post);
  assert.equal(await req, response);
  assert.equal(ds.relayDispatchStatus, 'accepted');
  assert.equal(ds.relayAcceptedPostSeq, '1');
  controller.enqueue(new TextEncoder().encode('intact'));
  controller.close();
  assert.equal(await response.text(), 'intact');
  await later();
  assert.equal(ds.relayTurnSeq, '1');
  assert.equal(ds.relaySseActive, '0');
  assert.ok(ds.relayLastTurnDoneAt);

  result = Promise.resolve(new Response(null, {status:503}));
  await win.fetch(url, post);
  assert.equal(ds.relayDispatchStatus, 'failed');
  assert.equal(ds.relayTurnIncomplete, '1');
  result = Promise.resolve(new Response(new ReadableStream({ start(c) { controller = c; } })));
  await win.fetch(url, post);
  controller.error(new Error('broken stream'));
  await later();
  assert.equal(ds.relayStreamIncomplete, '1');
  assert.equal(ds.relayTurnSeq, '1');
  result = Promise.reject(new Error('offline'));
  await assert.rejects(win.fetch(url, post), /offline/);
  assert.equal(ds.relaySseActive, '0');

  const a = new Xhr(), b = new Xhr();
  a.open('POST', url, true); b.open('POST', url);
  const body = new URLSearchParams('f.req=test');
  a.send(body); b.send(body);
  assert.deepEqual(a.openArgs, ['POST', url, true]);
  assert.equal(a.sendArgs[0], body);
  assert.equal(ds.relaySseActive, '1');
  a.headers(200); a.fire('loadend');
  assert.equal(ds.relayDispatchStatus, 'accepted');
  assert.equal(ds.relayTurnSeq, '2');
  assert.equal(ds.relaySseActive, '1');
  b.headers(403); b.fire('loadend');
  assert.equal(ds.relayStreamIncomplete, '1');
  assert.equal(ds.relayDispatchStatus, 'failed');
  assert.equal(ds.relaySseActive, '0');
  for (const event of ['abort', 'error', 'timeout']) {
    b.open('POST', url); b.send(body); b.headers(200);
    b.fire(event); b.fire('loadend');
    assert.equal(ds.relayDispatchStatus, 'failed');
    assert.equal(ds.relayTurnSeq, '2');
    assert.equal(ds.relaySseActive, '0');
  }
  b.open('POST', '/log'); b.send(body); b.headers(200); b.fire('loadend');
  assert.equal(ds.relayTurnSeq, '2');
}

function content() {
  // Run real CSS queries and node cloning against a disposable tree; add the few browser DOM methods used by the probe.
  HTMLElement.prototype.cloneNode = HTMLElement.prototype.clone;
  HTMLElement.prototype.append = function (text) { this.appendChild(new TextNode(text)); };
  const doc = parse('<rich-textarea><div contenteditable="true" hidden></div><div class="ql-editor" contenteditable="true">old</div></rich-textarea>' +
    '<input-area-v2><div class="trailing-actions-wrapper"><button aria-label="Micrófono"></button><button aria-label="Enviar mensaje"></button></div></input-area-v2>' +
    '<model-response>old answer</model-response><model-response><message-content><p>Primero<button>Copy</button></p><p>Segundo<mat-icon>favorite</mat-icon></p></message-content></model-response>');
  doc.createElement = name => parse('<' + name + '></' + name + '>').firstChild;
  doc.execCommand = () => false;
  doc.documentElement = { dataset: {} };
  const ctx = vm.createContext({ document: doc, window:{location:new URL('https://gemini.google.com/app/test')},
    navigator:{userAgent:'Chrome'}, URL, URLSearchParams, InputEvent:Event, setTimeout(){}, setInterval(){} });
  const exports = 'findComposerElement, findSendButton, setInputText, isGeneratingState, extractLastReplyPreview';
  vm.runInContext(source('bridge-content.js').replace(/\}\)\(\);\s*$/, 'globalThis.probe = {' + exports + '}; })();'), ctx);
  const p = ctx.probe;
  const editor = p.findComposerElement();
  assert.equal(editor, doc.querySelector('.ql-editor'));
  let input = false;
  editor.focus = () => {};
  editor.dispatchEvent = event => { input = event.type === 'input'; };
  Object.defineProperty(editor, 'innerHTML', {set() { throw new TypeError('TrustedHTML required'); }});
  p.setInputText(editor, 'uno\n\ntres');
  assert.deepEqual(editor.querySelectorAll('p').map(el => el.textContent), ['uno','\u200B','tres']);
  assert.ok(input);
  assert.equal(p.findSendButton().getAttribute('aria-label'), 'Enviar mensaje');
  assert.equal(p.extractLastReplyPreview(), 'Primero\nSegundo');
  const button = p.findSendButton();
  button.setAttribute('aria-label', 'Detener respuesta');
  assert.equal(p.findSendButton(), null);
  assert.ok(p.isGeneratingState());
  assert.equal(p.extractLastReplyPreview(), '');
  button.removeAttribute('aria-label');
  button.set_content('<mat-icon fonticon="send"></mat-icon>');
  assert.equal(p.findSendButton(), button);
  button.set_content('<mat-icon data-mat-icon-name="stop"></mat-icon>');
  assert.ok(p.isGeneratingState());
  button.remove();
  const body = doc.querySelector('message-content');
  body.append('字'.repeat(650));
  const preview = p.extractLastReplyPreview();
  assert.equal(preview.length, 600);
  assert.ok(preview.endsWith('…'));
  assert.ok(!body.textContent.includes('…'), 'the live reply was not modified');
  doc.documentElement.dataset.relaySseActive = '1';
  assert.equal(p.extractLastReplyPreview(), '');
}

async function background() {
  const calls = [];
  const tabs = [{id:1,url:'https://gemini.google.com/app/first'}, {id:2,url:'https://chatgpt.com/'}, {id:3,url:'https://claude.ai/new'}];
  const ctx = vm.createContext({ URL, URLSearchParams, navigator:{userAgent:'Chrome'}, setInterval(){}, setTimeout(){}, clearTimeout(){},
    chrome:{ runtime:{onMessage:{addListener(){}}}, scripting:{async executeScript(call){calls.push(call);}},
      tabs:{async query(){return tabs;}, onRemoved:{addListener(){}}, sendMessage(_id,_msg,cb){cb(null);}} } });
  vm.runInContext(source('background.js'), ctx);
  for (const t of tabs) await ctx.ensureTabScriptsInjected(t.id,t.url);
  assert.deepEqual(calls.filter(c=>c.world==='MAIN').map(c=>[c.target.tabId,c.files[0]]), [[1,'gemini-page-hook.js'],[2,'bridge-page-hook.js']]);
  assert.equal(calls.filter(c=>c.files[0]==='bridge-content.js').length, 3);
  const state = ctx.upsertTabStateCache('1', {last_reply_preview:'respuesta',last_reply_turn_seq:6}, tabs[0]);
  assert.equal(state.last_reply_preview,'respuesta');
  for (const known of [true,false]) {
    if (!known) state.updated_at = 0;
    const tab = (await ctx.collectOpenChatGptTabs())[0];
    assert.equal(tab.state_known,known);
    assert.equal(tab.last_reply_preview,'respuesta');
    assert.equal(tab.last_reply_turn_seq,6);
  }
  tabs[0].url = 'https://gemini.google.com/app/another';
  assert.equal((await ctx.collectOpenChatGptTabs())[0].last_reply_preview,'');
}

(async () => { await network(); content(); await background(); console.log('PASS Gemini hook, DOM and service worker contracts'); })()
  .catch(err => { console.error(err); process.exitCode = 1; });
