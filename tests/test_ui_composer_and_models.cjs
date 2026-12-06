const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('../ui-src/node_modules/typescript');

function loadTsModule(relPath) {
  const source = fs.readFileSync(path.join(__dirname, relPath), 'utf8');
  const compiled = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  }).outputText;
  const moduleObj = { exports: {} };
  vm.runInNewContext(compiled, {
    module: moduleObj,
    exports: moduleObj.exports,
    Date,
    Number,
    String,
    Array,
    Map,
    Set,
    Object,
    RegExp,
    Math,
  });
  return moduleObj.exports;
}

const formatters = loadTsModule('../ui-src/src/utils/formatters.ts');
const publicTunnel = loadTsModule('../ui-src/src/utils/publicTunnel.ts');

let passed = 0;
function check(name, fn) {
  fn();
  passed++;
  console.log('PASS ' + name);
}

check('Option B disambiguates duplicate model display titles with (id) while keeping unique titles clean', () => {
  const normalized = formatters.normalizeModelCatalogList([
    { id: 'gpt-6', slug: 'gpt-6', title: 'GPT-6', efforts: ['low', 'medium', 'high'] },
    { id: 'gpt-6-thinking', slug: 'gpt-6-thinking', title: 'GPT-6', efforts: ['medium', 'high', 'xhigh'] },
    { id: 'gpt-6-instant', slug: 'gpt-6-instant', title: 'GPT-6 Fast', efforts: ['none'] },
    { id: 'gpt-5-instant', slug: 'gpt-5-instant', title: 'GPT-6 Fast', efforts: ['none'] },
    { id: 'gpt-6-pro', slug: 'gpt-6-pro', title: 'GPT-6 Pro', efforts: ['high'] },
  ], 'chatgpt');

  assert.equal(normalized.length, 5);
  const byId = new Map(normalized.map((item) => [item.id, item]));
  assert.equal(byId.get('gpt-6').label, 'GPT-6');
  assert.equal(byId.get('gpt-6-thinking').label, 'GPT-6 (gpt-6-thinking)');
  assert.notEqual(byId.get('gpt-6').label, byId.get('gpt-6-thinking').label);
  assert.equal(byId.get('gpt-6-instant').label, 'GPT-6 Fast (gpt-6-instant)');
  assert.equal(byId.get('gpt-5-instant').label, 'GPT-6 Fast (gpt-5-instant)');
  assert.equal(byId.get('gpt-6-pro').label, 'GPT-6 Pro');
});

check('normalizeModelCatalogList preserves clean display when title matches id', () => {
  const normalized = formatters.normalizeModelCatalogList([
    { id: 'gemini-3-pro', title: 'gemini-3-pro' },
    { id: 'gemini-3-pro', title: 'gemini-3-pro' },
  ], 'gemini');
  assert.equal(normalized.length, 1);
  assert.equal(normalized[0].label, 'gemini-3-pro');
});

check('OAuth label formatters map permission, lifetime, platform, and expiry cleanly', () => {
  assert.equal(formatters.formatOAuthPermissionLabel('read'), '只读查看');
  assert.equal(formatters.formatOAuthPermissionLabel('daily'), '常规辅助');
  assert.equal(formatters.formatOAuthPermissionLabel('full'), '完整操作');

  assert.equal(formatters.formatOAuthLifetimeLabel('connection'), '仅本次连接');
  assert.equal(formatters.formatOAuthLifetimeLabel('1h'), '1 小时');
  assert.equal(formatters.formatOAuthLifetimeLabel('24h'), '24 小时');
  assert.equal(formatters.formatOAuthLifetimeLabel('7d'), '7 天');
  assert.equal(formatters.formatOAuthLifetimeLabel('long_term'), '长期有效');

  assert.equal(formatters.formatOAuthPlatformLabel('chatgpt'), 'ChatGPT');
  assert.equal(formatters.formatOAuthPlatformLabel('gemini'), 'Gemini');
  assert.equal(formatters.formatOAuthPlatformLabel('claude'), 'Claude');

  assert.equal(formatters.formatOAuthExpiryText(0), '跟随当前连接');
  assert.match(formatters.formatOAuthExpiryText(1800000000), /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$/);
});

check('describePublicTunnel aligns open+pending and open+unreachable action states across titlebar and popover', () => {
  const pendingView = publicTunnel.describePublicTunnel({
    Running: false,
    DesiredRunning: true,
    MappingState: 'open',
    AccessState: 'pending',
    CanStop: true,
  });
  assert.equal(pendingView.isOpen, true);
  assert.equal(pendingView.canStop, true);
  assert.equal(pendingView.text, '已开启 · 待验证');

  const unreachableView = publicTunnel.describePublicTunnel({
    Running: true,
    Mode: 'tailscale',
    DesiredRunning: true,
    MappingState: 'open',
    AccessState: 'unreachable',
  });
  assert.equal(unreachableView.isOpen, true);
  assert.equal(unreachableView.canStop, true);
  assert.equal(unreachableView.text, '已开启 · 待外部访问验证');

  const externalUnreachable = publicTunnel.describePublicTunnel({
    Running: true,
    Mode: 'external_url',
    DesiredRunning: true,
    MappingState: 'open',
    AccessState: 'unreachable',
  });
  assert.equal(externalUnreachable.text, '已开启 · 暂无法访问');
});

async function checkSlowConfigCommit() {
  const calls = [], releases = [], refs = [], states = [];
  let refIndex = 0, stateIndex = 0, now = 0;
  const noop = () => {};
  const modules = {
    'preact/hooks': {
      useState: (initial) => {
        const idx = stateIndex++;
        if (!(idx in states)) states[idx] = initial;
        return [states[idx], (next) => { states[idx] = typeof next === 'function' ? next(states[idx]) : next; }];
      },
      useEffect: noop,
      useRef: (initial) => refs[refIndex++] ??= { current: initial },
    },
    '../utils/formatters': formatters, './Dialogs': {}, '../services/hostBridge': {},
    '../services/studioHub': { postStudioAction: (_url, _token, payload) => {
      calls.push(payload);
      return payload.action === 'set_task_composer_config' ? new Promise(resolve => releases.push(resolve)) : Promise.resolve({});
    } },
  };
  const source = fs.readFileSync(path.join(__dirname, '../ui-src/src/components/TaskComposer.tsx'), 'utf8');
  const { outputText } = ts.transpileModule(source, { fileName: 'TaskComposer.tsx', compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.React, jsxFactory: 'h',
  } });
  const sandbox = { exports: {}, require: name => modules[name], h: require('../ui-src/node_modules/preact').h,
    Date: class extends Date { static now() { return now; } }, window: { setTimeout: noop, clearTimeout: noop } };
  vm.runInNewContext(outputText, sandbox);
  const preset = { provider: 'gemini', project_prefix: '', prompt_mode: 'direct' };
  function render() {
    refIndex = 0;
    stateIndex = 0;
    const view = sandbox.exports.TaskComposer({ isLaunchpad: true, sessionKey: '__new_task__', draft: '继续',
      infra: { profiles: { EnabledPlatforms: ['gemini'] } }, paneCount: 1,
      snapshot: { web_bridge: { session_bindings: { __new_task__: preset } } },
      onActionSettled: noop, onDraftChange: noop, onToast: noop });
    function* walk(node) {
      if (!node?.props) return;
      yield node;
      for (const child of [node.props.children].flat(Infinity)) yield* walk(child);
    }
    return [...walk(view)];
  }
  const entryTrigger = view => view.find(n => typeof n.props.className === 'string' && n.props.className.includes('composer-entry-trigger'));
  const entryInput = view => view.find(n => n.props['aria-label'] === 'Gemini 可选入口');
  const saveBtn = view => view.find(n => n.props.className === 'composer-entry-save-btn');
  function commitEntry(rawValue) {
    let v = render();
    if (!entryInput(v)) {
      entryTrigger(v).props.onClick();
      v = render();
    }
    entryInput(v).props.onInput({ currentTarget: { value: rawValue } });
    v = render();
    saveBtn(v).props.onClick();
  }
  const initialView = render();
  assert.equal(entryInput(initialView), undefined, 'entry input stays collapsed by default');
  commitEntry('/u/1/app');
  const flush = () => new Promise(resolve => setImmediate(resolve));
  await flush();
  now = 9000;
  const slowView = render();
  assert.equal(entryTrigger(slowView).props.className.includes('has-value'), true);
  assert.equal(entryTrigger(slowView).props.title.includes('https://gemini.google.com/u/1/app'), true);
  slowView.find(n => n.type === 'textarea').props.onKeyDown({ key: 'Enter', preventDefault: noop });
  commitEntry('/u/2/app');
  releases.shift()();
  await flush();
  assert.deepEqual(calls.map(c => c.action), ['set_task_composer_config', 'set_task_composer_config']);
  preset.carrier = 'Chrome:Profile 1';
  render();
  releases.shift()();
  await flush();
  assert.equal(calls[2].action, 'create_task');
  assert.equal(calls[2].project_prefix, 'https://gemini.google.com/u/2/app');
  assert.equal(calls[2].carrier, 'Chrome:Profile 1');
}

checkSlowConfigCommit().then(() => {
  console.log('PASS slow config commits keep optimistic edits and send the latest configuration');
  console.log(JSON.stringify({ suite: 'ui-composer-and-models', passed: passed + 1, failed: 0 }));
}).catch(err => { console.error(err); process.exitCode = 1; });
