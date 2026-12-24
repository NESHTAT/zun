'use strict';

const $ = selector => document.querySelector(selector);
const main = $('main'), feed = $('#feed'), input = $('textarea'), send = $('#send');
const key = location.hash.slice(1);
history.replaceState(null, '', '/');
const russian = document.documentElement.lang === 'ru';
const text = (en, ru) => russian ? ru : en;
if (russian) {
  for (const root of [document, $('#response').content]) {
    for (const el of root.querySelectorAll('[data-ru]')) el.textContent = el.dataset.ru;
    for (const el of root.querySelectorAll('[data-ru-label]')) {
      if (el.hasAttribute('title')) el.title = el.dataset.ruLabel;
      if (el.hasAttribute('aria-label')) el.setAttribute('aria-label', el.dataset.ruLabel);
    }
  }
  input.placeholder = 'Напишите сообщение…';
}
let state, sending = false, follow = true, submitted = '', transaction = '', prior = '';

function theme(dark) {
  document.documentElement.classList.toggle('dark', dark);
  $('#theme use').setAttribute('href', dark ? '#sun' : '#moon');
}
theme(matchMedia('(prefers-color-scheme: dark)').matches);
$('#theme').onclick = () => theme(!document.documentElement.classList.contains('dark'));

function bottom() {
  follow = true;
  main.scrollTop = main.scrollHeight;
  $('#bottom').hidden = true;
}
main.onscroll = () => {
  follow = main.scrollHeight - main.clientHeight - main.scrollTop < 50;
  $('#bottom').hidden = follow;
};
$('#bottom').onclick = bottom;
new ResizeObserver(() => { if (follow) bottom(); }).observe(feed);

function put(node, value) {
  if (node.textContent !== value) node.textContent = value;
}

function message(index, row) {
  let node = feed.children[index];
  if (row.role === 'user') {
    if (!node) {
      node = document.createElement('div');
      node.className = 'user';
      feed.append(node);
    }
    put(node, row.content);
    return;
  }
  if (!node) {
    node = $('#response').content.firstElementChild.cloneNode(true);
    const copy = node.querySelector('button');
    copy.onclick = async () => {
      try {
        await navigator.clipboard.writeText(node.querySelector('.answer').textContent);
        copy.querySelector('use').setAttribute('href', '#tick');
        setTimeout(() => copy.querySelector('use').setAttribute('href', '#copy'), 1300);
      } catch { $('#notice').textContent = text('Select the reply and press ⌘C.', 'Выделите ответ и нажмите ⌘C.'); }
    };
    feed.append(node);
  }
  node.classList.toggle('live', !!row.live);
  node.querySelector('button').hidden = !row.content;
  put(node.querySelector('small'), row.live ? (row.reasoning && !row.content ?
    text('thinking', 'размышляет') : text('replying', 'отвечает')) :
    row.partial ? text('incomplete reply', 'неполный ответ') : '');
  const details = node.querySelector('details');
  details.hidden = !row.reasoning;
  put(details.querySelector('div'), row.reasoning || '');
  put(node.querySelector('.answer'), row.content);
}

function controls() {
  const idle = state?.ready && !sending && !submitted;
  const prompt = input.value.trim();
  input.disabled = !idle;
  $('#starters').hidden = !idle || !!input.value || state.draft || state.busy;
  send.disabled = sending || (!state?.busy && (!idle || !prompt));
  send.classList.toggle('stop', !!state?.busy);
  send.querySelector('use').setAttribute('href', state?.busy ? '#square' : '#up');
  send.title = state?.starting ? text('Cancel launch', 'Отменить запуск') : state?.busy ? text('Stop', 'Остановить') :
    state?.startable ? text('Start and send', 'Запустить и отправить') : text('Send', 'Отправить');
  send.setAttribute('aria-label', send.title);
  $('#check').hidden = !state?.check;
  $('#check').disabled = !idle || !prompt;
  $('#new').disabled = !state || sending || state.busy || state.draft;
  $('#profile').disabled = !state;
}

function update(next) {
  const previous = state;
  state = next;
  const rows = [...next.messages];
  if (next.busy && !next.checking && !next.starting) {
    rows.push({role:'user', content:next.prompt}, {live:true, content:next.answer, reasoning:next.reasoning});
  } else if (next.partial) {
    if (submitted) rows.push({role:'user', content:submitted});
    rows.push({partial:true, content:next.partial});
  }
  if (feed.children.length > rows.length || [...feed.children].some((el,i) =>
    el.classList.contains('user') !== (rows[i]?.role === 'user'))) feed.replaceChildren();
  if (rows.length === 0 || !previous?.busy && next.busy) follow = true;
  $('#welcome').hidden = rows.length > 0;
  feed.hidden = !rows.length;
  rows.forEach((row, i) => message(i, row));
  if (!next.busy && submitted && next.transaction !== prior) {
    if (next.transaction !== transaction || next.retry) input.value = submitted;
    submitted = '';
  }
  put($('#model'), next.model || text('Choose a model in ZUN', 'Выберите модель в ZUN'));
  $('#thinking').hidden = next.external;
  $('#thinking input').checked = next.thinking;
  $('#thinking input').disabled = !next.adjustable;
  $('#limits').hidden = next.external || next.thinking;
  for (const button of $('#limits').children) {
    button.disabled = !next.adjustable;
    button.setAttribute('aria-pressed', Number(button.textContent) === next.limit);
  }
  put($('#explain'), next.external ? `${next.limit} ${text('tokens · Adjust in ZUN', 'токенов · Настраивается в ZUN')}` :
    next.thinking ? text('One question. 64 tokens for reasoning, reply and markers combined.',
      'Один вопрос. 64 токена на размышления, ответ и маркеры вместе.') :
    next.adjustable ? text('Includes end markers.', 'Включая маркеры конца ответа.') :
      text('End the session to change the limit.', 'Лимит можно изменить после завершения сессии.'));
  put($('#requests'), String(next.requests));
  put($('#usage'), `${next.input} / ${next.output}`);
  const metrics = $('#metrics');
  if (!previous || JSON.stringify(previous.metrics) !== JSON.stringify(next.metrics)) {
    metrics.hidden = !next.metrics.length;
    metrics.replaceChildren(...next.metrics.flatMap(({label, value}) => {
      const term = document.createElement('dt'), result = document.createElement('dd');
      put(term, label);
      put(result, value);
      return [term, result];
    }));
  }
  put($('#timing'), next.note);
  put($('#status'), next.starting ? next.note || text('Starting…', 'Запуск…') :
    next.checking ? text('Checking…', 'Проверка…') : next.busy ? text('Generating', 'Генерация') : text('On this Mac', 'На этом Mac'));
  $('#status').classList.add('online');
  put($('#notice'), next.error || (next.draft ? text('Send or clear the draft in ZUN first.', 'В ZUN есть черновик. Отправьте или очистите его.') :
    !next.ready && !next.busy ? text('Select an available model in ZUN.', 'Выберите доступную модель в ZUN.') :
    next.note && !next.messages.length ? next.note : ''));
  put($('#hint'), next.starting ? text('You can cancel startup', 'Запуск можно отменить') :
    next.startable ? (next.ended ? text('Enter starts the model in a new chat', 'Enter запустит модель в новом чате') :
      text('Enter to start and send · Shift+Enter for a new line', 'Enter — запустить и отправить · Shift+Enter — новая строка')) :
    next.ended ? text('Your next message starts a new chat', 'Следующее сообщение начнёт новый чат') :
    next.thinking ? text('Thinking · One question · 64 tokens', 'Размышления · Один вопрос · 64 токена') :
    text(`Up to ${next.limit} tokens per reply`, `До ${next.limit} токенов на ответ`) +
      ' · ' + (next.external ? text('Local server', 'Локальный сервер') : 'ZUN Metal'));
  controls();
  if (next.ready && !previous?.ready && !sending) input.focus({preventScroll:true});
  if (follow) bottom();
}

async function post(action, prompt = '', value = '') {
  const result = await fetch('/chat', {
    method:'POST', headers:{'X-ZUN':key,'Content-Type':'application/json'},
    body:JSON.stringify({action,prompt,value,selection:state?.selection,transaction}), credentials:'omit', redirect:'error'
  });
  if (!result.ok) throw new Error(String(result.status));
  return result;
}

async function act(action) {
  if (sending || !state) return;
  const prompt = input.value.trim();
  if (action === 'send' || action === 'check') {
    if (!prompt || !state.ready || submitted) return;
    prior = state.transaction;
    transaction = crypto.randomUUID();
    if (new TextEncoder().encode(prompt).length >= 4096) {
      put($('#notice'), text('Shorten the message to 4,095 bytes.', 'Сократите сообщение до 4095 байт.'));
      return;
    }
    if (!state.external && (/[\r\n]/.test(prompt) || prompt === '/exit')) {
      put($('#notice'), text('Enter one short line.', 'Введите одну короткую строку.'));
      return;
    }
  }
  sending = true;
  if (action === 'send') { submitted = prompt; input.value = ''; }
  controls();
  try {
    await post(action, action === 'send' || action === 'check' ? prompt : '');
    if (action === 'new') { input.value = ''; submitted = ''; }
  } catch {
    // The watch stream may confirm this command before its POST response is lost.
    if (action === 'send' && (!submitted || state?.transaction === transaction)) return;
    if (action === 'send') { input.value = prompt; submitted = ''; }
    put($('#notice'), text('Command failed. Check ZUN’s status.', 'Команда не выполнена. Проверьте состояние ZUN.'));
  } finally {
    sending = false;
    controls();
    if (state?.ready) input.focus();
  }
}

$('form').onsubmit = event => {
  event.preventDefault();
  act(state?.busy ? 'stop' : 'send');
};
const starters = {
  summary: text('Summarize the main points of this text:\n', 'Кратко изложи главное в этом тексте:\n'),
  ideas: text('Suggest five ideas for ', 'Предложи пять идей для '),
  plan: text('Help me make a step-by-step plan for ', 'Помоги составить пошаговый план для ')
};
$('#starters').onclick = event => {
  const key = event.target.dataset.start;
  if (!Object.hasOwn(starters, key) || input.disabled || input.value || state?.draft || state?.busy) return;
  input.value = starters[key];
  controls();
  input.focus();
};
input.oninput = controls;
input.onkeydown = event => {
  if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    if (!send.disabled) $('form').requestSubmit();
  }
};
$('#new').onclick = () => act('new');
$('#check').onclick = () => act('check');
$('#library').onclick = () => { $('#settings').hidePopover(); act('library'); };
$('#thinking input').onchange = async event => {
  const box = event.target;
  box.disabled = true;
  try { await post('thinking', '', box.checked ? 'on' : 'off'); }
  catch {
    box.checked = !!state?.thinking;
    box.disabled = !state?.adjustable;
    put($('#notice'), text('Could not change thinking mode.', 'Не удалось изменить режим размышлений.'));
  }
};
$('#limits').onclick = async event => {
  if (!event.target.matches('button:enabled')) return;
  try { await post('limit', '', event.target.textContent); }
  catch { put($('#notice'), text('Could not change the reply limit.', 'Не удалось изменить лимит ответа.')); }
};

async function connect() {
  try {
    if (!key) return;
    const response = await post('watch');
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
    let tail = '';
    while (true) {
      const {value, done} = await reader.read();
      if (done) break;
      const lines = (tail + value).split('\n');
      tail = lines.pop();
      for (const line of lines) update(JSON.parse(line));
    }
  } finally {
    state = null;
    if (submitted) input.value = submitted;
    controls();
    $('#status').classList.remove('online');
    put($('#status'), text('Disconnected', 'Нет связи'));
    put($('#notice'), text('Open “Chat in browser” from the ZUN menu.', 'Откройте «Чат в браузере» из меню ZUN.'));
  }
}
connect().catch(() => {});
