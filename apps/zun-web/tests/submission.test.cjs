// node --test apps/zun-web/tests/submission.test.cjs
const test = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const source = readFileSync(join(__dirname, '../chat.js'), 'utf8');

// Keep the command response pending while the separate watch stream advances.
function fixture() {
  const nodes = new Map();
  function element(selector) {
    if (!nodes.has(selector)) nodes.set(selector, {
      value: '', children: [], classList: {toggle() {}, add() {}, remove() {}},
      setAttribute() {}, focus() {}, replaceChildren() {}, querySelector: element
    });
    return nodes.get(selector);
  }
  const commands = [];
  const context = vm.createContext({
    document: {querySelector: element, documentElement: element('html'), body: element('body')},
    matchMedia: () => ({matches: false}), ResizeObserver: class { observe() {} },
    location: {hash: ''}, history: {replaceState() {}}, TextEncoder,
    crypto: {randomUUID: () => `tx-${commands.length}`},
    fetch: (_, options) => new Promise((resolve, reject) =>
      commands.push({...JSON.parse(options.body), resolve, reject}))
  });
  vm.runInContext(source, context);
  const watch = patch => context.update({
    messages: [], metrics: [], ready: true, external: true, transaction: 'old', ...patch
  });
  watch({});
  const input = element('textarea');
  input.value = 'hello';
  return {watch, input, notice: element('#notice'), commands, send: () => context.act('send'),
    start: key => element('#starters').onclick({target: {dataset: {start: key}}}),
    newChat: () => context.act('new'), element};
}

test('new chat cannot discard a local draft', async () => {
  const f = fixture();
  await f.newChat();
  assert.equal(f.input.value, 'hello');
  assert.equal(f.commands.length, 0);
});

test('a late history response cannot reveal titles after revocation', async () => {
  const f = fixture();
  f.watch({historyVersion:'enabled'});
  assert.equal(f.commands[0].action, 'history');
  f.watch({historyVersion:''});
  f.commands[0].resolve({ok:true,json:async () => [{title:'private'}]});
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(f.element('#history').hidden, true);
  assert.equal(f.element('#noChats').textContent, undefined);
});

test('starter edits only an empty draft, never sends or replaces user text', () => {
  const f = fixture();
  f.start('ideas');
  assert.equal(f.input.value, 'hello');
  f.input.value = '';
  f.watch({draft: true});
  f.start('plan');
  assert.equal(f.input.value, '');
  f.watch({});
  f.start('summary');
  assert.match(f.input.value, /^Summarize/);
  assert.equal(f.commands.length, 0);
});

for (const retry of [false, true]) {
  test(`watch finishes before failed POST, retry=${retry}`, async () => {
    const f = fixture();
    const pending = f.send();
    const {transaction, reject} = f.commands[0];
    f.watch({transaction, retry, error: retry ? 'limit' : ''});
    reject(new Error('connection lost'));
    await pending;
    assert.equal(f.input.value, retry ? 'hello' : '');
    assert.equal(f.notice.textContent, retry ? 'limit' : '');
    if (!retry) await f.send();
    assert.equal(f.commands.length, 1);
  });
}

test('accepted launch waits for the final watch state despite lost POST response', async () => {
  const f = fixture();
  const pending = f.send();
  const {transaction, reject} = f.commands[0];
  f.watch({transaction, ready: false, busy: true, starting: true});
  reject(new Error('connection lost'));
  await pending;
  assert.equal(f.input.value, '');
  f.watch({transaction, retry: true, error: 'cancelled'});
  assert.equal(f.input.value, 'hello');
  assert.equal(f.notice.textContent, 'cancelled');
});

test('unconfirmed rejection restores the draft and allows one retry', async () => {
  const f = fixture();
  const pending = f.send();
  f.watch({});
  f.commands[0].resolve({ok: false, status: 409});
  await pending;
  assert.equal(f.input.value, 'hello');
  const retry = f.send();
  await f.send();
  assert.equal(f.commands.length, 2);
  assert.notEqual(f.commands[1].transaction, f.commands[0].transaction);
  f.commands[1].resolve({ok: true});
  await retry;
  f.watch({transaction: f.commands[1].transaction});
  assert.equal(f.input.value, '');
});
