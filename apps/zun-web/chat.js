'use strict';

const $ = selector => document.querySelector(selector);
const main = $('main'), feed = $('#feed'), input = $('textarea'), send = $('#send');
const key = location.hash.slice(1);
history.replaceState(null, '', '/');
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
      } catch { $('#notice').textContent = 'Выделите ответ и нажмите ⌘C.'; }
    };
    feed.append(node);
  }
  node.classList.toggle('live', !!row.live);
  node.querySelector('button').hidden = !row.content;
  put(node.querySelector('small'), row.live ? (row.reasoning && !row.content ? 'размышляет' : 'отвечает') :
    row.partial ? 'неполный ответ' : '');
  const details = node.querySelector('details');
  details.hidden = !row.reasoning;
  put(details.querySelector('div'), row.reasoning || '');
  put(node.querySelector('.answer'), row.content);
}

function controls() {
  const idle = state?.ready && !sending && !submitted;
  const prompt = input.value.trim();
  input.disabled = !idle;
  send.disabled = sending || (!state?.busy && (!idle || !prompt));
  send.classList.toggle('stop', !!state?.busy);
  send.querySelector('use').setAttribute('href', state?.busy ? '#square' : '#up');
  send.title = state?.starting ? 'Отменить запуск' : state?.busy ? 'Остановить' :
    state?.startable ? 'Запустить и отправить' : 'Отправить';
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
  put($('#model'), next.model || 'Выберите модель в Studio');
  $('#thinking').hidden = next.external;
  $('#thinking input').checked = next.thinking;
  $('#thinking input').disabled = !next.adjustable;
  $('#limits').hidden = next.external || next.thinking;
  for (const button of $('#limits').children) {
    button.disabled = !next.adjustable;
    button.setAttribute('aria-pressed', Number(button.textContent) === next.limit);
  }
  put($('#explain'), next.external ? `${next.limit} токенов · Настраивается в Studio` :
    next.thinking ? 'Один вопрос. 64 токена на размышления, ответ и маркеры вместе.' :
    next.adjustable ? 'Включая маркеры конца ответа.' : 'Лимит можно изменить после завершения сессии.');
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
  put($('#status'), next.starting ? next.note || 'Запуск…' :
    next.checking ? 'Проверка…' : next.busy ? 'Генерация' : 'На этом Mac');
  $('#status').classList.add('online');
  put($('#notice'), next.error || (next.draft ? 'В Studio есть черновик. Отправьте или очистите его.' :
    !next.ready && !next.busy ? 'Выберите доступную модель в ZUN Studio.' :
    next.note && !next.messages.length ? next.note : ''));
  put($('#hint'), next.starting ? 'Запуск можно отменить' :
    next.startable ? (next.ended ? 'Enter запустит модель в новом чате' : 'Enter — запустить и отправить · Shift+Enter — новая строка') :
    next.ended ? 'Следующее сообщение начнёт новый чат' :
    next.thinking ? 'Размышления · Один вопрос · 64 токена' :
    `До ${next.limit} токенов на ответ · ${next.external ? 'Локальный сервер' : 'ZUN Metal'}`);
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
      put($('#notice'), 'Сократите сообщение до 4095 байт.');
      return;
    }
    if (!state.external && (/[\r\n]/.test(prompt) || prompt === '/exit')) {
      put($('#notice'), 'Введите одну короткую строку.');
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
    put($('#notice'), 'Команда не выполнена. Проверьте состояние Studio.');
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
    put($('#notice'), 'Не удалось изменить режим размышлений.');
  }
};
$('#limits').onclick = async event => {
  if (!event.target.matches('button:enabled')) return;
  try { await post('limit', '', event.target.textContent); }
  catch { put($('#notice'), 'Не удалось изменить лимит ответа.'); }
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
    put($('#status'), 'Нет связи');
    put($('#notice'), 'Откройте «Чат в браузере» из меню ZUN Studio.');
  }
}
connect().catch(() => {});
