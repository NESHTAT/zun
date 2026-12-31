// node --test apps/zun-web/tests/submission.test.cjs
const test = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const source = readFileSync(join(__dirname, '../chat.js'), 'utf8');

// Keep the command response pending while the separate watch stream advances.
function fixture(connected = false) {
  const nodes = new Map();
  function element(selector) {
    if (!nodes.has(selector)) nodes.set(selector, {
      value: '', children: [], classList: {toggle() {}, add() {}, remove() {}},
      setAttribute() {}, focus() {}, replaceChildren() { this.children = []; },
      append(child) { this.children.push(child); }, querySelector: element,
      addEventListener() {}, querySelectorAll: () => [], style: {}, dataset: {},
      getContext: () => ({clearRect() {}, measureText: () => ({width: 10})}),
      getBoundingClientRect: () => ({top: 0}), scrollTo() {}
    });
    return nodes.get(selector);
  }
  const commands = [];
  const listeners = new Map();
  const context = vm.createContext({
    document: {querySelector: element, documentElement: element('html'), body: element('body'),
      createElement: element, querySelectorAll: () => [], addEventListener() {}, fonts: {ready: Promise.resolve()}},
    window: {
      addEventListener(name, callback) { listeners.set(name, callback); },
      removeEventListener(name, callback) { if (listeners.get(name) === callback) listeners.delete(name); }
    }, getComputedStyle: () => ({}), CSS: {supports: () => true},
    setInterval() {}, requestAnimationFrame() {},
    matchMedia: () => ({matches: false}), ResizeObserver: class { observe() {} },
    location: {hash: connected ? '#fixture' : ''}, history: {replaceState() {}}, TextEncoder,
    AbortController, TextDecoderStream, setTimeout: callback => queueMicrotask(callback),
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
  function warns() {
    let prevented = false;
    listeners.get('beforeunload')?.({preventDefault() { prevented = true; }});
    return prevented;
  }
  return {watch, input, warns, notice: element('#notice'), commands, send: () => context.act('send'),
    start: key => element('#starters').onclick({target: {dataset: {start: key}}}),
    newChat: () => context.act('new'), element, fadingWords: context.fadingWords, context};
}

test('copy feedback follows the latest attempt and preserves unrelated notices', async () => {
  const {context, element, notice} = fixture();
  const button = element('.copy'), timers = [];
  let icon, late;
  button.querySelector('use').setAttribute = (_, value) => { icon = value; };
  context.setTimeout = callback => timers.push(callback);
  context.navigator = {clipboard: {writeText: async value => {
    if (value === 'denied') throw Error('denied');
    if (value === 'pending') await new Promise(resolve => { late = resolve; });
  }}};
  await context.copyText(button, 'first');
  assert.equal(icon, '#tick');
  const pending = context.copyText(button, 'pending');
  await context.copyText(button, 'denied');
  late();
  await pending;
  assert.equal(icon, '#copy');
  assert.match(notice.textContent, /⌘C/);
  await context.copyText(button, 'retry');
  assert.equal(notice.textContent, '');
  timers[0]();
  assert.equal(icon, '#tick');
  notice.textContent = 'offline';
  await context.copyText(button, 'another');
  assert.equal(notice.textContent, 'offline');
  timers.at(-1)();
  assert.equal(icon, '#copy');
});

test('a late cancellation cannot stop the next reading of the same answer', () => {
  const {context, element} = fixture();
  const spoken = [];
  let stops = 0;
  context.SpeechSynthesisUtterance = class {};
  context.speechSynthesis = {
    getVoices: () => [{lang:'ru-RU', localService:true}],
    speak: u => spoken.push(u), cancel: () => stops++
  };
  const button = element('.read');
  for (let i = 0; i < 3; i++) context.readAnswer(button, 'Пример');
  spoken[0].onerror();
  assert.equal(stops, 1);
  assert.equal(button.title, 'Остановить озвучку');
  spoken[1].onend();
  assert.equal(button.title, 'Озвучить ответ');
});

const flush = () => new Promise(resolve => setImmediate(resolve));
for (const accepted of [true, false]) {
  test(`reconnect reconciles a lost send without replay, accepted=${accepted}`, async () => {
    const f = fixture(true);
    f.watch({historyEnabled:true, chats:[{id:'one',title:'Archived'}]});
    const pending = f.send();
    const [watch, send] = f.commands;
    send.reject(new Error('lost acknowledgement'));
    watch.reject(new Error('lost stream'));
    await pending;
    await flush();
    assert.equal(f.element('#chats').children.length, 0);
    assert.deepEqual(f.commands.map(c => c.action), ['watch','send','watch']);
    const snapshot = {messages:[], metrics:[], ready:true, transaction:accepted ? send.transaction : 'old'};
    f.commands[2].resolve({ok:true, body:new ReadableStream({
      start(controller) { controller.enqueue(new TextEncoder().encode(JSON.stringify(snapshot) + '\n')); }
    })});
    await flush();
    assert.equal(f.input.value, accepted ? '' : 'hello');
    assert.equal(f.input.disabled, false);
    assert.equal(f.commands.length, 3);
  });
}

test('revoked watch access ends reconnects and leaves the draft available', async () => {
  const f = fixture(true);
  f.commands[0].resolve({ok:false, status:403});
  await flush();
  assert.equal(f.commands.length, 1);
  assert.equal(f.input.value, 'hello');
  assert.equal(f.element('#send').disabled, true);
  assert.match(f.notice.textContent, /меню ZUN/);
});

test('stream fades keep Unicode words intact and skip large unbroken runs', () => {
  const {fadingWords} = fixture();
  for (const text of ['  ', '👩‍💻\nПривет  мир', 'a b c d e  ', 'код\tи\u00a0текст\n']) {
    assert.deepEqual([...fadingWords(text)], text.match(/\S+\s*/gu)?.slice(-4) || []);
  }
  const long = '👩‍💻'.repeat(5000);
  assert.deepEqual([...fadingWords(long)], []);
  assert.deepEqual([...fadingWords(long + '  один два')], ['один ', 'два']);
});

test('session distinguishes loaded and planned engines and clears stale readings', () => {
  const f = fixture();
  f.watch({engine:'metal', loadedEngine:'oMLX', plannedEngine:'ZUN Metal · DFlash', contextWindow:131072});
  assert.equal(f.element('#loaded').textContent, 'oMLX');
  assert.equal(f.element('#planned').textContent, 'ZUN Metal · DFlash');
  assert.equal(f.element('#context').textContent, '128K');
  f.watch({engine:'metal', modelStatus:'Нет связи'});
  for (const id of ['loaded','planned','context']) assert.equal(f.element('#' + id).textContent, '—');
  f.watch({});
  assert.equal(f.element('#engineSummary').hidden, true);
  assert.equal(f.input.value, 'hello');
  assert.equal(f.commands.length, 0);
});

test('only tab-local input needs a warning, not a native draft', () => {
  const f = fixture();
  f.input.oninput();
  assert.ok(f.warns());
  f.input.value = '';
  f.input.oninput();
  assert.ok(!f.warns());
  f.watch({draft:true});
  assert.ok(!f.warns());
  assert.equal(f.commands.length, 0);
});

test('new chat cannot discard a local draft', async () => {
  const f = fixture();
  await f.newChat();
  assert.equal(f.input.value, 'hello');
  assert.equal(f.commands.length, 0);
});

test('a running model shows the actual mode and locks browser changes', () => {
  const f = fixture();
  f.watch({launchProfile:true, profile:'auto', profileLocked:false});
  assert.equal(f.element('#mode').value, 'auto');
  assert.equal(f.element('#mode').disabled, false);
  f.watch({launchProfile:true, profile:'balanced', profileLocked:true});
  assert.equal(f.element('#mode').value, 'balanced');
  assert.equal(f.element('#mode').disabled, true);
  f.watch({launchProfile:true, profile:'quiet', profileLocked:true, profileReason:'питание от батареи'});
  assert.match(f.element('#performance').title, /батареи/);
  f.watch({});
  assert.equal(f.element('#performance').title, '');
  assert.equal(f.element('#performance').hidden, true);
});

test('Qwen4 engine changes preserve the draft and hide Metal modes for oMLX', async () => {
  const f = fixture();
  assert.equal(f.element('#qwenEngine').hidden, true);
  f.watch({engine:'metal', effort:'low', hasOMLX:false, profile:'quiet'});
  assert.equal(f.element('#omlx').disabled, true);
  f.watch({engine:'metal', effort:'high', hasOMLX:true, selection:'s'});
  const change = f.element('#engine').onchange({target:{value:'omlx'}});
  assert.equal(f.commands[0].action, 'engine');
  assert.equal(f.commands[0].value, 'omlx');
  f.watch({engine:'omlx', effort:'high', hasOMLX:true, hasMetal:false, profile:'quiet', profileLocked:true});
  f.commands[0].resolve({ok:true});
  await change;
  assert.equal(f.element('#engine').value, 'omlx');
  assert.equal(f.element('#metal').disabled, true);
  assert.equal(f.element('#effort').value, 'high');
  assert.equal(f.element('#performance').hidden, true);
  assert.equal(f.element('#engine').disabled, true);
  assert.equal(f.input.value, 'hello');
});

test('built-in Qwen4 changes effort without unlocking the running power profile', async () => {
  const f = fixture();
  f.watch({engine:'', effort:'low', profile:'quiet', profileLocked:true, selection:'s'});
  assert.equal(f.element('#qwenEngine').hidden, false);
  assert.equal(f.element('#engineChoice').hidden, true);
  assert.equal(f.element('#mode').disabled, true);
  assert.equal(f.element('#effort').disabled, false);
  const changed = f.element('#effort').onchange({target:{value:'xhigh'}});
  assert.equal(f.commands[0].action, 'effort');
  assert.equal(f.commands[0].value, 'xhigh');
  assert.equal(f.element('#effort').disabled, true);
  f.watch({engine:'', effort:'xhigh', profile:'quiet', profileLocked:true});
  f.commands[0].resolve({ok:true});
  await changed;
  assert.equal(f.element('#effort').value, 'xhigh');
  assert.equal(f.element('#mode').disabled, true);
});

test('revoking history removes titles even when an update contains cached entries', () => {
  const f = fixture();
  const chats = [{id:'old', title:'private'}];
  f.watch({historyEnabled:true, chats});
  assert.equal(f.element('#chats').children[0].textContent, 'private');
  f.watch({historyEnabled:false, chats});
  assert.equal(f.element('#chats').children.length, 0);
});

test('starters edit only an empty draft and never send', () => {
  const f = fixture();
  f.start('ideas');
  assert.equal(f.input.value, 'hello');
  f.input.value = '';
  f.watch({draft:true});
  f.start('plan');
  assert.equal(f.input.value, '');
  f.watch({});
  f.start('summary');
  assert.ok(f.input.value.length > 0);
  assert.equal(f.commands.length, 0);
});

for (const retry of [false, true]) {
  test(`watch finishes before failed POST, retry=${retry}`, async () => {
    const f = fixture();
    const pending = f.send();
    const {transaction, reject} = f.commands[0];
    assert.ok(f.warns());
    f.watch({transaction, retry, error: retry ? 'limit' : ''});
    reject(new Error('connection lost'));
    await pending;
    assert.equal(f.input.value, retry ? 'hello' : '');
    assert.equal(f.warns(), retry);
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
