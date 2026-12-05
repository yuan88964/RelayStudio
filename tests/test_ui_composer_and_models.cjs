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

console.log(JSON.stringify({ suite: 'ui-composer-and-models', passed, failed: 0 }));
