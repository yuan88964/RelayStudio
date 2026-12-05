const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('../ui-src/node_modules/typescript');
const source = fs.readFileSync(path.join(__dirname, '../ui-src/src/utils/publicTunnel.ts'), 'utf8');
const compiled = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS } }).outputText;
const moduleExports = {};
vm.runInNewContext(compiled, { exports: moduleExports, Date });
const { describePublicTunnel, formatTunnelCheckTime, formatTunnelCheckSource } = moduleExports;
let passed = 0;
function check(name, fn) { fn(); passed++; console.log('PASS ' + name); }
const opened = { Running: true, Mode: 'tailscale', MappingState: 'open', AccessState: 'unreachable', CanStop: true, ErrorReason: '', LocalProbeBlocked: true };
check('failed public probe keeps open status and close control with calm managed label', () => {
  const view = describePublicTunnel(opened);
  assert.equal(view.text, '已开启 · 待外部访问验证');
  assert.equal(view.canStop, true);
  assert.equal(view.isOpen, true);
  const extView = describePublicTunnel({ ...opened, Mode: 'external_url', ErrorReason: 'timeout' });
  assert.equal(extView.text, '已开启 · 暂无法访问');
});
check('mapping evidence outranks a stale Running value', () => {
  assert.equal(describePublicTunnel({ ...opened, Running: false }).isOpen, true);
});
check('pending mapping is not rendered healthy from a legacy hint', () => {
  assert.equal(describePublicTunnel({ ...opened, AccessState: 'pending', HealthPhase: 'Online' }).text, '已开启 · 待验证');
});
check('local probe is not external platform proof', () => {
  assert.equal(describePublicTunnel({ ...opened, AccessState: 'verified', CheckSource: 'local_public' }).text, '已开启 · 正常');
});
check('an independent client receipt may identify external proof', () => {
  assert.equal(describePublicTunnel({ ...opened, AccessState: 'verified', CheckSource: 'external_client' }).text, '已开启 · 外部已验证');
});
check('running without an access result is not verified', () => {
  const view = describePublicTunnel({ ...opened, AccessState: undefined, HealthPhase: 'Online' });
  assert.equal(view.text, '已开启 · 待验证');
  assert.equal(view.tone, 'warn');
});
check('stop operation wins over a delayed check result', () => {
  assert.equal(describePublicTunnel({ ...opened, AccessState: 'verified', Operation: 'stopping' }).text, '关闭中');
});
check('explicitly closed mapping stays closed', () => {
  const view = describePublicTunnel({ Running: false, MappingState: 'closed', AccessState: 'verified', DesiredRunning: false, CanStop: false });
  assert.equal(view.text, '未开启');
  assert.equal(view.canStop, false);
});
check('unknown mapping does not claim it is closed', () => {
  assert.equal(describePublicTunnel({ Running: false, MappingState: 'unknown' }).text, '入口状态待确认');
});
check('pending intent can be cancelled even without a running mapping', () => {
  assert.equal(describePublicTunnel({ Running: false, DesiredRunning: true }).canStop, true);
});
check('missing and invalid check times do not fabricate results', () => {
  assert.equal(formatTunnelCheckTime(), '尚无记录');
  assert.equal(formatTunnelCheckTime('bad'), '时间待确认');
  assert.equal(formatTunnelCheckSource(), '尚未检查');
  assert.equal(formatTunnelCheckSource('local_public'), '本机公网路径');
});
console.log(JSON.stringify({ suite: 'public-tunnel-ui', passed, failed: 0 }));
