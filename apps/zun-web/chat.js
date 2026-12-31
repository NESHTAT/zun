'use strict';

const $ = selector => document.querySelector(selector);
const main = $('main'), feed = $('#feed'), input = $('textarea'), send = $('#send');
const key = location.hash.slice(1);
history.replaceState(null, '', '/');
let state, sending = false, submitted = '', transaction = '', prior = '';
let watchController, offlineSelection;
const reduced = matchMedia('(prefers-reduced-motion: reduce)');
const form = $('form');
const measure = document.createElement('canvas').getContext('2d');
let jpeg = '', readingPhoto = false, photoRevision = 0;
let editTarget = '';
function endEdit() {
  editTarget = '';
  $('#editing').hidden = true;
}
$('#cancelEdit').onclick = () => {
  endEdit();
  removePhoto();
  input.value = '';
  controls();
  input.focus();
};
const attach = $('#attach'), filePicker = $('#photoFile');
function removePhoto() {
  photoRevision++;
  jpeg = '';
  readingPhoto = false;
  $('#preview canvas').getContext('2d').clearRect(0,0,96,72);
  $('#preview').hidden = true;
}
async function preparePhoto(file) {
  if (!file || !state?.vision || !state.ready || sending || submitted) return;
  removePhoto();
  const revision = photoRevision;
  readingPhoto = true;
  controls();
  let bitmap;
  try {
    if (!['image/jpeg','image/png','image/webp'].includes(file.type) || file.size > 32*1024*1024) throw Error();
    bitmap = await createImageBitmap(file);
    if (revision !== photoRevision || !state?.vision) return;
    if (bitmap.width * bitmap.height > 64e6) throw Error();
    const canvas = document.createElement('canvas');
    const ratio = Math.min(1,1536/Math.max(bitmap.width,bitmap.height));
    canvas.width = Math.max(1,Math.round(bitmap.width*ratio));
    canvas.height = Math.max(1,Math.round(bitmap.height*ratio));
    const ctx = canvas.getContext('2d');
    ctx.fillStyle = '#fff';
    ctx.fillRect(0,0,canvas.width,canvas.height);
    ctx.drawImage(bitmap,0,0,canvas.width,canvas.height);
    const encoded = canvas.toDataURL('image/jpeg',.86).split(',')[1];
    if (!encoded || encoded.length > 2796200) throw Error();
    const preview = $('#preview canvas').getContext('2d');
    const scale = Math.min(96/canvas.width,72/canvas.height);
    const w = canvas.width*scale, h = canvas.height*scale;
    preview.drawImage(canvas,(96-w)/2,(72-h)/2,w,h);
    jpeg = encoded;
    $('#preview').hidden = false;
    put($('#notice'),'');
  } catch {
    if (revision === photoRevision) put($('#notice'),'Выберите JPEG, PNG или WebP до 32 МБ и 64 Мп.');
  } finally {
    bitmap?.close();
    if (revision === photoRevision) { readingPhoto = false; controls(); input.focus(); }
  }
}
attach.onclick = () => filePicker.click();
filePicker.onchange = () => { const file = filePicker.files[0]; filePicker.value = ''; preparePhoto(file); };
$('#removePhoto').onclick = () => {
  removePhoto(); controls(); input.focus();
};
input.onpaste = event => {
  if (state?.vision && event.clipboardData.files.length) {
    event.preventDefault();
    preparePhoto(event.clipboardData.files[0]);
  }
};

let speaking, activeUtterance;
function stopVoice() {
  if (!speaking) return;
  speaking.querySelector('use').setAttribute('href','#speaker');
  speaking.title = 'Озвучить ответ';
  speaking.setAttribute('aria-label', speaking.title);
  speaking = null;
  activeUtterance = null;
  speechSynthesis.cancel();
}
function readAnswer(button, value) {
  const same = speaking === button;
  stopVoice();
  if (same) return;
  const lang = /[А-Яа-яЁё]/.test(value) ? 'ru' : 'en';
  const voice = speechSynthesis.getVoices().find(v => v.localService && v.lang.startsWith(lang));
  if (!voice) { put($('#notice'),'Для озвучки установите локальный голос для этого языка.'); return; }
  const utterance = new SpeechSynthesisUtterance(value);
  utterance.voice = voice;
  utterance.lang = voice.lang;
  speaking = button;
  activeUtterance = utterance;
  button.querySelector('use').setAttribute('href','#square');
  button.title = 'Остановить озвучку';
  button.setAttribute('aria-label',button.title);
  utterance.onend = utterance.onerror = () => { if (activeUtterance === utterance) stopVoice(); };
  speechSynthesis.speak(utterance);
}
window.addEventListener('pagehide',stopVoice);

// Keep the browser's native warning only while this tab holds recoverable input.
function warnBeforeLeaving(event) {
  event.preventDefault();
  event.returnValue = true;
}

function resizeInput() {
  const buttons = [...$('.tools').children].filter(el => !el.hidden);
  const used = buttons.reduce((total, el) => total + el.offsetWidth, (buttons.length - 1) * 6);
  const style = getComputedStyle(input);
  measure.font = `${style.fontSize} ${style.fontFamily}`;
  const room = form.clientWidth - used - 48 - (attach.hidden ? 0 : 46);
  form.classList.toggle('expanded', !!jpeg || input.value.includes('\n') || measure.measureText(input.value).width > room);
  if (!CSS.supports('field-sizing:content')) {
    input.style.height = 'auto';
    input.style.height = `${input.scrollHeight}px`;
  }
}
new ResizeObserver(resizeInput).observe(form);
document.fonts.ready.then(resizeInput);

const hints = ['Сообщение…','Задайте вопрос…','Обсудите идею…','Разберите код…'];
let hintIndex = 0;
setInterval(() => {
  if (reduced.matches || document.hidden || !feed.hidden || input.value || input.disabled || getSelection()?.toString()) return;
  hintIndex = (hintIndex + 1) % hints.length;
  if (measure.measureText(hints[hintIndex]).width > input.clientWidth - 24) return;
  input.placeholder = hints[hintIndex];
  input.classList.add('roll');
}, 7000);
input.addEventListener('animationend', () => input.classList.remove('roll'));

const mobile = matchMedia('(max-width:767px)');
const rail = $('#rail'), query = $('#query'), turns = $('#turns');
const wide = matchMedia('(min-width:1140px)');
const session = $('#settings'), sessionToggle = $('#sessionToggle');
let sessionOpener = sessionToggle;
function section(id) {
  $('#profile').setAttribute('aria-expanded', String(!session.hidden && id === 'configuration'));
  for (const button of document.querySelectorAll('.sections button')) {
    const pane = document.getElementById(button.getAttribute('aria-controls'));
    pane.hidden = pane.id !== id;
    button.setAttribute('aria-pressed', String(!pane.hidden));
    if (!pane.hidden) pane.scrollTop = 0;
  }
}
function showSession(open, opener) {
  const drawer = open && !wide.matches;
  const restore = !$('#sessionShade').hidden || (document.activeElement && session.contains(document.activeElement));
  if (opener) sessionOpener = opener;
  if (drawer && mobile.matches && !$('#shade').hidden) sidebar(false);
  session.hidden = !open;
  $('#sessionShade').hidden = !drawer;
  document.body.classList.toggle('inspecting', open);
  sessionToggle.setAttribute('aria-expanded', String(open));
  $('#profile').setAttribute('aria-expanded', String(open && !$('#configuration').hidden));
  rail.inert = drawer || (mobile.matches && document.body.classList.contains('folded'));
  for (const el of document.querySelectorAll('header,main,footer')) el.inert = drawer || !$('#shade').hidden;
  if (drawer || (open && opener)) $('#closeSession').focus({preventScroll:true});
  else if (!open && restore) (sessionOpener.disabled ? sessionToggle : sessionOpener).focus({preventScroll:true});
}
for (const button of document.querySelectorAll('.sections button')) {
  button.onclick = () => section(button.getAttribute('aria-controls'));
}
sessionToggle.onclick = () => showSession(session.hidden, sessionToggle);
$('#sessionShade').onclick = $('#closeSession').onclick = () => showSession(false);
$('#profile').onclick = () => { section('configuration'); showSession(true, $('#profile')); };
$('#sessionModel').onclick = () => { section('configuration'); $('.sections button:nth-child(2)').focus(); };
$('#lastReply').onclick = () => { section('replyInfo'); $('.sections button:last-child').focus(); };
wide.onchange = () => showSession(wide.matches);
let questions = [];
function sidebar(open) {
  const wasOpen = !$('#shade').hidden;
  const hadFocus = document.activeElement && rail.contains(document.activeElement);
  const drawer = mobile.matches && open;
  document.body.classList.toggle('folded', !open);
  rail.inert = mobile.matches && !open;
  $('#shade').hidden = !drawer;
  for (const el of document.querySelectorAll('header,main,footer')) el.inert = drawer;
  $('#mobileMenu').setAttribute('aria-expanded', String(drawer));
  $('#fold').setAttribute('aria-expanded', String(open));
  $('#fold').setAttribute('aria-label', open ? 'Свернуть панель' : 'Развернуть панель');
  if (drawer) $('#collapse').focus();
  if (!open) {
    query.hidden = true;
    query.value = '';
    filterQuestions();
    if (mobile.matches && (wasOpen || hadFocus)) $('#mobileMenu').focus();
    else if (hadFocus) $('#fold').focus({preventScroll:true});
  }
}
function filterQuestions() {
  const needle = query.value.trim().toLocaleLowerCase();
  for (const [i, button] of [...turns.children].entries()) {
    const row = questions[i];
    button.hidden = !!needle && ![row.content, row.reply].some(value => value.toLocaleLowerCase().includes(needle));
  }
  for (const button of $('#chats').children) button.hidden = !button.textContent.toLocaleLowerCase().includes(needle);
  $('#noMatch').hidden = !needle || !!$('#outline').querySelector('button:not([hidden])');
}
function chatList(next) {
  const list = $('#chats');
  const title = next.messages[0]?.content?.slice(0,100);
  const entries = next.historyEnabled ? next.chats || [] : [];
  const signature = JSON.stringify([title,entries,next.historyEnabled]);
  if (list.signature === signature) return;
  list.signature = signature;
  list.replaceChildren();
  $('#find').title = next.historyEnabled ? 'Поиск по названиям и текущему диалогу' : 'Поиск по диалогу';
  $('#find').setAttribute('aria-label', $('#find').title);
  $('#chatHeading').hidden = !next.historyEnabled || (!title && !entries.length);
  if (!next.historyEnabled) return;
  for (const chat of title ? [{title}, ...entries] : entries) {
    const button = document.createElement('button');
    button.textContent = chat.title || 'Чат';
    if (!chat.id) button.setAttribute('aria-current', 'true');
    else button.dataset.chat = chat.id;
    button.onclick = async () => {
      if (mobile.matches) sidebar(false);
      if (!chat.id) { main.scrollTop = main.scrollHeight; return; }
      if (button.disabled || !state?.canResume) return;
      sending = true;
      controls();
      try { await post('resume', '', '', chat.id); }
      catch { put($('#notice'), 'Не удалось открыть чат. Проверьте, нет ли черновика в ZUN.'); }
      finally { sending = false; controls(); }
    };
    list.append(button);
  }
}
function outline(rows) {
  const next = [];
  rows.forEach((row, i) => {
    if (row.role === 'user') next.push({i, content:row.content, reply:rows[i+1]?.content || ''});
  });
  const changed = questions.length !== next.length || next.some((q,i) => q.content !== questions[i].content || q.i !== questions[i].i);
  questions = next;
  if (changed) {
    turns.replaceChildren(...questions.map(({i, content}) => {
      const item = document.createElement('button');
      item.textContent = content.trim().slice(0,160);
      item.onclick = () => {
        if (mobile.matches) sidebar(false);
        main.scrollTo({top:feed.children[i].offsetTop - 12, behavior:reduced.matches?'instant':'smooth'});
      };
      return item;
    }));
  }
  if (changed || query.value) filterQuestions();
}
function find() {
  sidebar(true);
  query.hidden = false;
  query.focus();
  query.select();
}
query.oninput = filterQuestions;
query.onkeydown = event => {
  if (event.key === 'Enter') $('#outline').querySelector('button:not([hidden]):enabled')?.click();
};
$('#fold').onclick = () => sidebar(document.body.classList.contains('folded'));
$('#shade').onclick = $('#collapse').onclick = () => sidebar(false);
$('#mobileMenu').onclick = () => sidebar(true);
$('#find').onclick = find;
mobile.onchange = () => { if (!wide.matches && !session.hidden) showSession(false); sidebar(!mobile.matches); };
sidebar(!mobile.matches);
section('overview');
showSession(wide.matches);
document.addEventListener('keydown', event => {
  if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
    event.preventDefault();
    if (!$('#sessionShade').hidden) showSession(false);
    find();
  } else if (event.key === 'Escape' && !session.hidden && (!wide.matches || session.contains(document.activeElement))) {
    showSession(false);
  } else if (event.key === 'Escape' && !query.hidden) {
    query.value = '';
    query.hidden = true;
    filterQuestions();
    $('#find').focus();
  } else if (event.key === 'Escape' && mobile.matches) sidebar(false);
});

function theme(dark) {
  document.documentElement.classList.toggle('dark', dark);
  $('#theme use').setAttribute('href', dark ? '#sun' : '#moon');
}
const systemTheme = matchMedia('(prefers-color-scheme: dark)');
const appearance = $('#theme select');
function syncTheme() {
  appearance.value = state?.appearance || 'system';
  theme(appearance.value === 'system' ? systemTheme.matches : appearance.value === 'dark');
}
systemTheme.onchange = syncTheme;
syncTheme();
appearance.onchange = async () => {
  try { await post('theme', '', appearance.value); }
  catch { syncTheme(); put($('#notice'), 'Не удалось изменить тему ZUN.'); }
};

function bottom() {
  // A smooth scroll would aim at an obsolete end while more text arrives.
  main.scrollTo({top:main.scrollHeight,behavior:reduced.matches || state?.busy ? 'instant' : 'smooth'});
}
function distanceToEnd() {
  return main.scrollHeight - main.clientHeight - main.scrollTop;
}
function coversReplyActions() {
  // The floating shortcut sits just above the footer. Probe its footprint
  // even when hidden, without walking every message in a long conversation.
  const {left, width, top} = $('footer').getBoundingClientRect();
  return [7, 28, 49].some(offset =>
    document.elementsFromPoint(left + width / 2, top - offset)
      .some(element => element.matches('.author')));
}
main.onscroll = () => {
  $('#bottom').hidden = distanceToEnd() <= 2 || coversReplyActions();
  const active = questions.findLastIndex(({i}) => feed.children[i]?.offsetTop <= main.scrollTop + 40);
  const current = turns.children[Math.max(0,active)];
  const previous = turns.querySelector('[aria-current]');
  if (previous !== current) {
    previous?.removeAttribute('aria-current');
    current?.setAttribute('aria-current','location');
  }
};
$('#bottom').onclick = bottom;
function questionTop() {
  const question = feed.querySelector('.user:last-of-type');
  return question ? question.offsetTop - 12 : null;
}
function positionTurn(pin = false, follow = false) {
  if (feed.hidden) { $('#bottom').hidden = true; return; }
  const target = questionTop();
  if (target === null) return;
  feed.style.minHeight = `${target + main.clientHeight}px`;
  if (pin) main.scrollTo({top:target,behavior:reduced.matches?'instant':'smooth'});
  else if (follow) main.scrollTop = main.scrollHeight;
  main.onscroll();
}
const resizeChat = new ResizeObserver(() => positionTurn());
resizeChat.observe(main);
resizeChat.observe(feed);

function put(node, value) {
  if (node.textContent !== value) node.textContent = value;
}

// Only create known elements. Model output never becomes HTML or a URL.
const originals = new WeakMap();
function inlineText(el, text) {
  let start = 0;
  for (const match of text.matchAll(/`([^`]+)`|\*\*([^*]+)\*\*|~~([^~]+)~~/g)) {
    const part = document.createElement(match[1] ? 'code' : match[2] ? 'strong' : 'del');
    part.textContent = match[1] || match[2] || match[3];
    el.append(text.slice(start, match.index), part);
    start = match.index + match[0].length;
  }
  el.append(text.slice(start));
}
const copyHint = 'Выделите текст и нажмите ⌘C.';
let copyAttempt = 0, copiedIcon = null;
async function copyText(button, value) {
  const attempt = ++copyAttempt;
  copiedIcon?.setAttribute('href', '#copy');
  copiedIcon = null;
  try {
    await navigator.clipboard.writeText(value);
  } catch {
    if (attempt === copyAttempt) put($('#notice'), copyHint);
    return;
  }
  if (attempt !== copyAttempt) return;
  if ($('#notice').textContent === copyHint) put($('#notice'), '');
  copiedIcon = button.querySelector('use');
  copiedIcon.setAttribute('href', '#tick');
  setTimeout(() => {
    if (attempt !== copyAttempt) return;
    copiedIcon.setAttribute('href', '#copy');
    copiedIcon = null;
  }, 1300);
}
function codeBlock(language, text) {
  const box = document.createElement('section'), bar = document.createElement('div');
  const pre = document.createElement('pre'), code = document.createElement('code');
  const button = $('#response').content.querySelector('.copy').cloneNode(true);
  button.title = 'Скопировать код';
  button.setAttribute('aria-label', button.title);
  button.onclick = () => copyText(button, text);
  const label = document.createElement('span'), wrap = document.createElement('button');
  label.textContent = language.trim() || 'Код';
  label.title = label.textContent;
  wrap.type = 'button';
  wrap.textContent = 'Перенос';
  wrap.title = 'Перенос длинных строк';
  wrap.setAttribute('aria-pressed', 'false');
  wrap.onclick = () => {
    wrap.setAttribute('aria-pressed', String(pre.classList.toggle('wrapped')));
  };
  box.className = 'snippet';
  bar.append(label, wrap, button);
  code.textContent = text;
  pre.append(code);
  box.append(bar, pre);
  return box;
}
function formatReply(node, text) {
  if (originals.get(node) === text) return;
  originals.set(node, text);
  const lines = text.split(/\r?\n/);
  if (lines.length > 256 || text.length > 32768) { node.textContent = text; return; }
  const cells = s => s?.includes('|') ? s.trim().replace(/^\||\|$/g,'').split('|').map(v => v.trim()) : [];
  const parts = document.createDocumentFragment();
  for (let i = 0; i < lines.length;) {
    const line = lines[i++], head = cells(line);
    if (line.startsWith('```')) {
      const start = i;
      while (i < lines.length && lines[i].trim() !== '```') i++;
      parts.append(codeBlock(line.slice(3), lines.slice(start, i++).join('\n')));
      continue;
    }
    const rule = head.length >= 2 && head.length <= 10 ? cells(lines[i]) : [];
    if (rule.length && head.length === rule.length && rule.every(v => /^:?-{3,}:?$/.test(v))) {
      const wrap = document.createElement('div'), table = document.createElement('table');
      wrap.className = 'tableWrap';
      i++;
      function addRow(values, tag) {
        const row = table.insertRow();
        for (const v of values) {
          const cell = document.createElement(tag);
          inlineText(cell, v);
          row.append(cell);
        }
      }
      addRow(head,'th');
      while (i < lines.length && !lines[i].startsWith('```') && cells(lines[i]).length === head.length)
        addRow(cells(lines[i++]),'td');
      const box = document.createElement('section');
      const copy = $('#response').content.querySelector('.copy').cloneNode(true);
      box.className = 'tableBlock';
      copy.title = 'Скопировать таблицу для Numbers или Excel';
      copy.setAttribute('aria-label', copy.title);
      copy.append('Копировать таблицу');
      copy.onclick = () => {
        const rows = Array.from(table.rows, row => Array.from(row.cells, cell =>
          cell.textContent.replace(/[\t\r\n]+/g, ' ')
        ).join('\t'));
        copyText(copy, rows.join('\n'));
      };
      wrap.append(table);
      box.append(copy, wrap);
      parts.append(box);
      continue;
    }
    const marker = line.match(/^(#{1,3}|[-*]|>) /);
    const token = marker?.[1];
    const block = document.createElement(token?.startsWith('#') ? `h${token.length+1}` :
      token === '>' ? 'blockquote' : line === '---' ? 'hr' : 'div');
    if (token === '-' || token === '*') block.className = 'bullet';
    if (line !== '---') inlineText(block, marker ? line.slice(marker[0].length) : line);
    parts.append(block);
  }
  node.replaceChildren(parts);
}

// Swift publishes the paced prefix. Only the newest four words need DOM nodes.
const fades = new WeakMap();
function fadingWords(text) {
  // Skip a partial leading word, including a split surrogate pair. A long
  // unbroken run (e.g. a URL) stays solid instead of fading on every update.
  let end = text.length;
  const floor = Math.max(0, end - 512);
  const words = [];
  while (end > floor && words.length < 4) {
    let start = end;
    while (start > floor && /\s/u.test(text[start - 1])) start--;
    if (start === floor) break;
    while (start > floor && !/\s/u.test(text[start - 1])) start--;
    if (start > 0 && !/\s/u.test(text[start - 1])) break;
    words.unshift(text.slice(start, end));
    end = start;
  }
  return words;
}
function answer(node, row) {
  const old = fades.get(node);
  if (old?.value === row.content && row.live && !reduced.matches) return;
  if (old) clearTimeout(old.timer);
  if (!row.live || reduced.matches || !row.content) {
    fades.delete(node);
    if (old) node.replaceChildren();
    if (!row.live) formatReply(node, row.content);
    else { originals.delete(node); node.textContent = row.content; }
    return;
  }
  originals.delete(node);
  const words = fadingWords(row.content);
  let start = row.content.length - words.join('').length;
  const continuing = old && row.content.startsWith(old.value);
  const prefix = continuing ? old.prefix : document.createTextNode('');
  if (!continuing) node.replaceChildren(prefix);
  if (continuing && start >= prefix.length) {
    if (start > prefix.length) prefix.appendData(row.content.slice(prefix.length, start));
  } else prefix.data = row.content.slice(0, start);
  const spans = new Map();
  for (const [i, word] of words.entries()) {
    const span = continuing && old.spans.get(start) || document.createElement('span');
    const alpha = .4 + (words.length - i - 1) * .15;
    span.style.opacity = String(Math.max(Number(span.style.opacity), alpha));
    put(span, word);
    if (!span.parentNode) node.append(span);
    spans.set(start, span);
    start += word.length;
  }
  if (continuing) for (const [pos, span] of old.spans) if (!spans.has(pos)) span.remove();
  fades.set(node,{prefix, spans, value:row.content, timer:setTimeout(() => settle(node),180)});
}
function settle(node) {
  for (const span of fades.get(node)?.spans.values() || []) span.style.opacity = '1';
}

function message(index, row) {
  let node = feed.children[index];
  if (row.role === 'user') {
    if (!node) {
      node = document.createElement('div');
      node.className = 'user';
      const edit = document.createElement('button');
      edit.className = 'editQuestion';
      edit.title = 'Изменить в новой ветке';
      edit.setAttribute('aria-label',edit.title);
      edit.append($('#new svg').cloneNode(true));
      edit.onclick = () => {
        if (edit.disabled || !node.dataset.id) return;
        input.value = node.querySelector('span').textContent;
        editTarget = node.dataset.id;
        $('#editing').hidden = false;
        controls();
        input.focus();
      };
      node.append(document.createElement('span'),edit);
      feed.append(node);
    }
    node.dataset.id = row.id || '';
    node.querySelector('button').hidden = !row.id || !state.branchable;
    put(node.querySelector('span'), row.content);
    return;
  }
  if (!node) {
    node = $('#response').content.firstElementChild.cloneNode(true);
    const copy = node.querySelector('.copy');
    const stats = node.querySelector('.stats');
    const panel = node.querySelector('.turnStats');
    stats.onclick = () => {
      panel.hidden = !panel.hidden;
      stats.setAttribute('aria-expanded',String(!panel.hidden));
    };
    const hint = node.querySelector('.actionHint');
    for (const button of node.querySelectorAll('[data-op]')) {
      button.onclick = async () => {
        if (button.dataset.reason) {
          put(hint, button.dataset.reason);
          return;
        }
        if (button.disabled || sending || !node.dataset.id) return;
        put(hint, '');
        const op = button.dataset.op;
        stopVoice();
        sending = true;
        controls();
        try {
          await post('answer','',op,node.dataset.id);
        } catch { put($('#notice'),'Ответ изменился или в ZUN есть черновик.'); return; }
        finally { sending = false; controls(); }
        if (op === 'branch') input.focus();
      };
    }
    const read = node.querySelector('.read');
    const original = () => originals.get(node.querySelector('.answer')) ?? node.querySelector('.answer').textContent;
    read.onclick = () => readAnswer(read, original());
    copy.onclick = () => copyText(copy, original());
    feed.append(node);
  }
  node.classList.toggle('live', !!row.live);
  const sources = node.querySelector('.sources');
  if (sources.dataset.turn !== (row.id || '')) {
    sources.dataset.turn = row.id || '';
    sources.replaceChildren();
    const cards = document.createElement('div');
    cards.className = 'sourceGrid';
    (row.sources || []).slice(0,5).forEach((entry, i) => {
      let url;
      try { url = new URL(typeof entry === 'string' ? entry : entry.url); } catch { return; }
      if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) return;
      const link = document.createElement('a');
      link.href = url.href;
      link.rel = 'noopener noreferrer';
      link.target = '_blank';
      link.title = url.href;
      const host = document.createElement('span'), number = document.createElement('b');
      const domain = document.createElement('bdi'), title = document.createElement('strong');
      number.textContent = String(i + 1);
      domain.textContent = url.hostname;
      host.append(number,domain);
      title.textContent = entry.title || url.hostname;
      link.append(host,title);
      cards.append(link);
    });
    if (cards.childElementCount) {
      const head = document.createElement('div'), label = document.createElement('span'), count = document.createElement('b');
      head.className = 'sourceHead';
      label.textContent = 'Источники';
      count.textContent = String(cards.childElementCount);
      head.append(label,count);
      if (cards.childElementCount > 2) {
        const toggle = document.createElement('button');
        function expand(open) {
          toggle.textContent = open ? 'Свернуть' : 'Все источники';
          toggle.setAttribute('aria-expanded', String(open));
          [...cards.children].slice(2).forEach(link => { link.hidden = !open; });
        }
        toggle.onclick = () => expand(toggle.getAttribute('aria-expanded') !== 'true');
        expand(false);
        head.append(toggle);
      }
      sources.append(head,cards);
    }
  }
  node.classList.toggle('searching', !!row.live && !!state.searching);
  if (node.dataset.id !== (row.id || '')) {
    if (node.contains(speaking)) stopVoice();
    node.dataset.id = row.id || '';
    put(node.querySelector('.actionHint'), '');
    node.querySelector('.turnStats').hidden = true;
    node.querySelector('.stats').setAttribute('aria-expanded','false');
    node.querySelector('details').open = false;
  }
  node.querySelector('.author .copy').hidden = !row.content;
  node.querySelector('.read').hidden = !row.content || !('speechSynthesis' in window);
  const stats = node.querySelector('.stats');
  stats.hidden = !row.stats;
  put(stats.querySelector('span'), row.stats || '');
  put(node.querySelector('.turnStats'), row.details || '');
  const contextNote = node.querySelector('.contextNote');
  contextNote.hidden = !row.contextNote;
  put(contextNote, row.contextNote || '');
  stats.title = row.details || '';
  node.querySelector('.versions').hidden = !(row.count > 1);
  put(node.querySelector('.versions span'),row.count > 1 ? `${row.position}/${row.count}` : '');
  for (const button of node.querySelectorAll('[data-op]')) {
    const op = button.dataset.op;
    button.hidden = !row.id || !state.branchable;
    button.disabled = (op === 'previous' && row.position <= 1) || (op === 'next' && row.position >= row.count);
    button.dataset.photo = String(op === 'regenerate' && !!row.image);
  }
  put(node.querySelector('.author small'), row.live ? (row.reasoning && !row.content ? 'размышляет' : 'отвечает') :
    row.partial ? 'неполный ответ' : '');
  const details = node.querySelector('details');
  details.hidden = !row.reasoning;
  put(details.querySelector('div'), row.reasoning || '');
  answer(node.querySelector('.answer'), row);
}

$('#lookup select').onchange = async event => {
  try { await post('lookup', '', event.target.value); }
  catch { controls(); put($('#notice'), 'Не удалось переключить поиск.'); }
};

let requestingMode = false;
function canChangeQwen(key) {
  if (!state?.[key] || requestingMode || state.busy || sending) return false;
  // The built-in engine locks its power profile at launch, not its next reply's effort.
  return !state.profileLocked || (key === 'effort' && !state.engine);
}
for (const key of ['engine', 'effort']) {
  $('#' + key).onchange = async event => {
    if (!canChangeQwen(key)) return;
    const value = event.target.value;
    requestingMode = true;
    controls();
    try { await post(key, '', value); }
    catch { put($('#notice'), 'Не удалось изменить параметры модели. Проверьте состояние сервера.'); }
    finally { requestingMode = false; controls(); }
  };
}
$('#mode').onchange = async event => {
  const mode = event.target.value;
  if (!state?.profile || requestingMode || state.profileLocked || state.busy || sending) return;
  requestingMode = true;
  controls();
  put($('#modeNotice'), 'Меняем режим…');
  try {
    await post('mode', '', mode);
    put($('#modeNotice'), '');
  } catch {
    put($('#modeNotice'), 'Не удалось сменить режим. Дождитесь окончания ответа и попробуйте снова.');
  } finally { requestingMode = false; controls(); }
};
function controls() {
  const idle = state?.ready && !sending && !submitted && !requestingMode;
  $('#qwenEngine').hidden = !state?.engine && !state?.effort;
  $('#engineChoice').hidden = !state?.engine;
  $('#omlx').disabled = !state?.hasOMLX;
  $('#metal').disabled = state?.hasMetal === false;
  for (const key of ['engine', 'effort']) {
    const select = $('#' + key);
    select.disabled = !canChangeQwen(key);
    if (!requestingMode) select.value = state?.[key] || '';
  }
  $('#performance').hidden = !state?.profile || state.engine === 'omlx';
  $('#performance').title = state?.profileReason ? `Авто при запуске: ${state.profileReason}` : '';
  put($('#modeHint'), state?.launchProfile
    ? (state.profileLocked ? 'Для смены режима остановите модель на Mac.' : 'Общий режим для всех окон. Применяется при запуске модели.')
    : 'Режим общий для всех окон. После смены модель загрузится заново при следующем вопросе.');
  $('#mode').disabled = !state?.profile || state.profileLocked || state.busy || requestingMode || sending || !!jpeg || readingPhoto;
  if (!requestingMode) $('#mode').value = state?.profile || '';
  const prompt = input.value.trim();
  input.disabled = !idle;
  attach.hidden = !state?.vision;
  $('#lookup').hidden = !state?.lookup;
  $('#lookup select').value = state?.lookup || 'off';
  $('#lookup select').disabled = !idle || !!jpeg;
  $('#lookup').classList.toggle('active', !!state?.lookup && state.lookup !== 'off');
  $('#lookup').classList.toggle('auto', state?.lookup === 'auto');
  attach.disabled = !idle || readingPhoto;
  $('#mediaInfo').hidden = !state?.vision;
  $('#removePhoto').disabled = !!submitted || sending;
  send.disabled = sending || (!state?.busy && (!idle || !prompt || readingPhoto));
  send.classList.toggle('stop', !!state?.busy);
  send.querySelector('use').setAttribute('href', state?.busy ? '#square' : '#up');
  send.title = state?.starting ? 'Отменить запуск' : state?.busy ? 'Остановить' :
    state?.startable ? 'Запустить и отправить' : 'Отправить';
  send.setAttribute('aria-label', send.title);
  $('#check').hidden = !state?.check;
  $('#check').disabled = !idle || !prompt;
  const occupied = !!input.value || !!jpeg || readingPhoto || !!editTarget;
  if (occupied || submitted) window.addEventListener('beforeunload', warnBeforeLeaving);
  else window.removeEventListener('beforeunload', warnBeforeLeaving);
  $('#starters').hidden = !idle || occupied || state.draft || state.busy;
  $('#quickNew').disabled = $('#new').disabled = !state || sending || !!submitted || state.busy || state.draft || occupied;
  $('#cancelEdit').disabled = sending || !!submitted;
  for (const edit of feed.querySelectorAll('.editQuestion')) edit.disabled = !idle || occupied;
  $('#chooseModel').disabled = $('#library').disabled = $('#preferences').disabled = appearance.disabled = !state;
  $('#control').hidden = !state?.vision;
  $('#temporary').hidden = !state || state.saved !== false || !state.messages.length;
  for (const button of $('#chats').querySelectorAll('[data-chat]')) {
    button.disabled = !state?.canResume || occupied || sending || !!submitted;
  }
  const reason = state?.draft ? 'Сначала отправьте или очистите черновик в ZUN на Mac.' :
    occupied ? 'Сначала отправьте или очистите черновик в этой вкладке.' :
    sending || submitted || state?.busy || requestingMode ? 'Дождитесь завершения запроса.' :
    !idle ? 'Проверьте подключение и доступность модели в ZUN.' : '';
  for (const button of feed.querySelectorAll('[data-op]')) {
    const explain = button.disabled ? '' : reason || (button.dataset.photo === 'true' ? 'Для повтора прикрепите фото заново.' : '');
    const disabled = String(button.disabled || !!explain);
    if (button.dataset.reason === explain && button.getAttribute('aria-disabled') === disabled) continue;
    const hint = button.closest('article').querySelector('.actionHint');
    if (hint.textContent === button.dataset.reason) put(hint, '');
    button.dataset.reason = explain;
    button.setAttribute('aria-disabled', disabled);
    button.title = explain || button.getAttribute('aria-label');
    button.setAttribute('aria-description', explain);
  }
  $('#profile').disabled = !state;
  resizeInput();
}

function sessionInfo(next, phase) {
  put($('#sessionModel span'), next ? next.model || 'Выберите модель в ZUN' : '—');
  put($('#sessionStatus'), next?.loadedEngine && phase.startsWith('В памяти') ? '' : phase);
  put($('#engineHint'), next?.plannedEngine ? `Следующий ответ: ${next.plannedEngine}` : '');
  $('#engineSummary').hidden = !next?.engine && !next?.contextWindow;
  put($('#loaded'), next?.loadedEngine || '—');
  put($('#planned'), next?.plannedEngine || '—');
  put($('#context'), next?.contextWindow === 1048576 ? '1M' : next?.contextWindow ? `${next.contextWindow / 1024}K` : '—');
  const reply = next?.messages.findLast(row => row.role === 'assistant');
  const summary = reply && next.lastAnswer;
  $('#answerSummary').hidden = !summary && !reply?.stats;
  $('#lastReply').classList.toggle('hasSpeed', !!summary?.speed);
  put($('#lastReply span'), summary ? summary.speed || '' : reply?.stats || '');
  put($('#estimate'), summary?.speed && summary.estimated ? 'Оценка скорости' : '');
  const times = [['#firstText', summary?.first], ['#totalTime', summary?.total], ['#outputTokens', summary?.output]];
  $('#replyTimes').hidden = times.every(([, value]) => value == null);
  for (const [selector, value] of times) {
    const cell = $(selector);
    cell.hidden = value == null;
    put(cell, value ?? '');
  }
  put($('#replyDetails'), reply?.details || reply?.stats || (reply ? 'Нет данных об ответе' : 'Здесь появятся показатели после ответа.'));
}

function update(next) {
  const previous = state;
  // Only follow after the reader has moved past the pinned question to the end.
  // Measure before rendering: both streaming and final Markdown change the height.
  const live = previous?.busy && !previous.starting && !previous.checking;
  const target = live ? questionTop() : null;
  const follow = target !== null && main.scrollTop > target + 2 && distanceToEnd() <= 2;
  const selection = previous?.selection ?? offlineSelection;
  if (selection !== next.selection || !next.vision && jpeg) removePhoto();
  if (next.busy || next.messages.length !== previous?.messages.length) stopVoice();
  state = next;
  syncTheme();
  chatList(next);
  const rows = [...next.messages];
  if (next.busy && !next.checking && !next.starting) {
    rows.push({role:'user', content:next.prompt}, {live:true, content:next.answer, reasoning:next.reasoning});
  } else if (next.partial) {
    if (submitted || next.prompt) rows.push({role:'user', content:submitted || next.prompt});
    rows.push({partial:true, content:next.partial});
  }
  if (feed.children.length > rows.length || [...feed.children].some((el,i) =>
    el.classList.contains('user') !== (rows[i]?.role === 'user'))) feed.replaceChildren();
  const morph = previous && !reduced.matches && feed.hidden !== !rows.length;
  const oldTop = morph ? form.getBoundingClientRect().top : 0;
  document.body.classList.toggle('start', !rows.length);
  $('#welcome').hidden = rows.length > 0;
  feed.hidden = !rows.length;
  rows.forEach((row, i) => message(i, row));
  outline(rows);
  if (rows.length) input.placeholder = hints[0];
  if (!next.busy && submitted && next.transaction !== prior) {
    if (next.transaction !== transaction || next.retry) input.value = submitted;
    else { removePhoto(); endEdit(); }
    submitted = '';
  }
  if (editTarget && !submitted && (!rows.some(row => row.id === editTarget) || selection !== next.selection)) endEdit();
  put($('#activeModel'), next.model || 'Выберите модель в ZUN');
  $('#profile').title = 'Параметры чата';
  $('#thinking').hidden = next.external;
  $('#thinking input').checked = next.thinking;
  $('#thinking input').disabled = !next.adjustable;
  $('#limits').hidden = next.external || next.thinking;
  for (const button of $('#limits').children) {
    button.disabled = !next.adjustable;
    button.setAttribute('aria-pressed', Number(button.textContent) === next.limit);
  }
  put($('#explain'), next.external ? `${next.limit} токенов · Настраивается в ZUN` :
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
  const phase = next.searching ? 'Ищу источники' : next.starting ? 'Запуск модели' :
    next.checking ? 'Проверка' : next.busy ? (next.answer ? 'Пишу ответ' :
      next.reasoning ? 'Размышляю' : 'Подготовка') : next.modelStatus || 'На этом Mac';
  const badge = $('#status');
  sessionInfo(next, phase);
  put(badge, phase);
  badge.title = phase;
  badge.dataset.phase = next.busy || next.starting || next.searching || phase === 'Генерация' || phase === 'Загрузка модели…'
    ? 'working' : phase === 'Нет связи' || phase === 'Запуск приостановлен' ? 'warning' :
    phase === 'Запуск по запросу' ? 'idle' : 'ready';
  put($('#notice'), next.error || (next.draft ? 'В ZUN есть черновик. Отправьте или очистите его.' :
    !next.ready && !next.busy ? 'Выберите доступную модель в ZUN.' :
    next.note && !next.messages.length ? next.note : ''));
  put($('#hint'), next.vision ? '' : next.starting ? 'Запуск можно отменить' :
    next.startable ? (next.ended ? 'Enter запустит модель в новом чате' : 'Enter — запустить и отправить · Shift+Enter — новая строка') :
    next.ended ? 'Следующее сообщение начнёт новый чат' :
    next.thinking ? 'Размышления · Один вопрос · 64 токена' :
    `До ${next.limit} токенов на ответ · ${next.external ? 'Локальный сервер' : 'ZUN Metal'}`);
  controls();
  if (morph) {
    const distance = oldTop - form.getBoundingClientRect().top;
    $('footer').animate([{transform:`translateY(${distance}px)`},{transform:'translateY(0)'}],
                        {duration:320,easing:'cubic-bezier(.22,1,.36,1)'});
  }
  if (next.ready && !previous?.ready && !sending && !mobile.matches && document.activeElement === document.body) input.focus({preventScroll:true});
  const switched = !previous?.busy && previous?.messages.at(-1)?.id !== next.messages.at(-1)?.id;
  const started = next.busy && !next.starting && !next.checking && !live;
  positionTurn(!previous || started || switched, follow);
}

async function post(action, prompt = '', value = '', target = '') {
  const result = await fetch('/chat', {
    method:'POST', headers:{'X-ZUN':key,'Content-Type':'application/json'},
    signal:action === 'watch' ? watchController.signal : undefined,
    body:JSON.stringify({action,prompt,value,target,selection:state?.selection,transaction,lookup:state?.lookup,
      jpeg:action === 'send' && jpeg ? jpeg : undefined}), credentials:'omit', redirect:'error'
  });
  if (!result.ok) throw Object.assign(new Error(String(result.status)), {status:result.status});
  return result;
}

async function act(action) {
  if (sending || !state) return;
  if (action === 'new' && (submitted || input.value || jpeg || readingPhoto || editTarget || state.draft || state.busy)) return;
  const prompt = input.value.trim();
  if (action === 'send' || action === 'check') {
    if (!prompt || !state.ready || submitted || readingPhoto) return;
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
    await post(action, action === 'send' || action === 'check' ? prompt : '', '', action === 'send' ? editTarget : '');
    if (action === 'new') { input.value = ''; submitted = ''; }
  } catch (error) {
    // The watch stream may confirm this command before its POST response is lost.
    if (action === 'send' && (!submitted || state?.transaction === transaction)) return;
    if (action === 'send' && !error.status && key) {
      // Resolve an ambiguous delivery against a fresh snapshot, never replay the POST.
      watchController?.abort();
      return;
    }
    if (action === 'send') { input.value = prompt; submitted = ''; }
    put($('#notice'), 'Команда не выполнена. Проверьте состояние ZUN.');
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
  summary: 'Кратко изложи главное в этом тексте:\n',
  ideas: 'Предложи пять идей для ',
  plan: 'Помоги составить пошаговый план для '
};
$('#starters').onclick = event => {
  const key = event.target.dataset.start;
  if (!Object.hasOwn(starters, key) || input.disabled || input.value || state?.draft || state?.busy ||
      jpeg || readingPhoto || editTarget) return;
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
$('#quickNew').onclick = $('#new').onclick = () => {
  if (mobile.matches) sidebar(false);
  act('new');
};
$('#check').onclick = () => act('check');
$('#chooseModel').onclick = () => $('#library').click();
for (const action of ['library','control','preferences','temporary']) $(`#${action}`).onclick = () => {
  if (mobile.matches) sidebar(false);
  act(action === 'temporary' || action === 'preferences' ? 'settings' : action);
};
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

function disconnected(retry) {
  if (state) offlineSelection = state.selection;
  state = null;
  chatList({messages:[],historyEnabled:false});
  sessionInfo(null, 'Нет связи');
  $('#metrics').hidden = true;
  for (const id of ['requests','usage','timing']) put($('#' + id), '—');
  if (!retry && submitted) {
    input.value = submitted;
    submitted = '';
  }
  controls();
  if (!retry) input.disabled = false;
  $('#status').dataset.phase = 'warning';
  $('#status').title = 'Нет связи';
  put($('#status'), 'Нет связи');
  put($('#notice'), retry ? 'Восстанавливаем связь с ZUN…' : 'Откройте «Чат в браузере» из меню ZUN.');
}

async function connect() {
  if (!key) return disconnected(false);
  let failures = 0;
  while (true) {
    watchController = new AbortController();
    try {
      const response = await post('watch');
      const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
      let tail = '';
      while (true) {
        const {value, done} = await reader.read();
        if (done) break;
        const lines = (tail + value).split('\n');
        tail = lines.pop();
        for (const line of lines) {
          const next = JSON.parse(line);
          if (!state && submitted && !sending && next.transaction === prior) {
            input.value = submitted;
            submitted = '';
          }
          update(next);
          failures = 0;
        }
      }
    } catch (error) {
      if (error.status === 401 || error.status === 403) return disconnected(false);
    } finally {
      watchController.abort();
      watchController = null;
    }
    if (++failures > 5) return disconnected(false);
    disconnected(true);
    await new Promise(resolve => setTimeout(resolve, 500 * 2 ** (failures - 1)));
  }
}
connect().catch(() => {});
