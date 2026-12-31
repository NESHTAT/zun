const lang = new URLSearchParams(location.search).get("lang");
const ru = lang === "ru" || (lang !== "en" && navigator.language.startsWith("ru"));
const t = (en, russian) => ru ? russian : en;
document.documentElement.lang = t("en", "ru");
if (ru) document.title = "Модели для Mac — ZUN";
for (const a of document.querySelectorAll('a[href^="../"], a[aria-current]')) {
  a.search = `?lang=${document.documentElement.lang}`;
}

// Wireframe cross-sections, drawn once. Decorative, not benchmark data.
const layers = document.getElementById("layers");
for (let i = 0; i < 47; i++) {
  const ring = document.createElementNS(layers.namespaceURI, "ellipse");
  ring.setAttribute("rx", "105");
  ring.setAttribute("ry", "39");
  ring.setAttribute("transform", `translate(${120 + i * 3.5} 110) rotate(${i * 3 - 69})`);
  ring.setAttribute("stroke-width", i % 23 ? ".75" : "1.6");
  layers.append(ring);
}

const hf = "https://huggingface.co/";
const home = `../?lang=${document.documentElement.lang}`;
const source = t("Source weights", "Исходные веса");
const memory = t("Memory planner", "Расчёт памяти");
const launch = t("In ZUN", "В ZUN");
const rows = [
  {
    name: "Qwen3 4B Instruct", variant: "2507 · ZUN Q4 / NESHTAT", type: "MLX", size: 2.263,
    context: 256, speed: 150.2, status: "Hugging Face",
    note: t("NESHTAT converted Qwen’s BF16 model to MLX using affine 4-bit quantization in groups of 64. Run it with MLX-LM. 256K is the configuration limit, not a tested window.",
      "NESHTAT преобразовала BF16-веса Qwen в MLX Q4: 4 бита, группы по 64. Для запуска нужен MLX-LM. 256K — предел конфигурации, не проверенное окно."),
    result: t("M5 Max · 36 GB · One 64-token run: 150.2 tok/s vs 48.1 for BF16. Peak MLX memory: 2.49 vs 8.11 GB. Both passed 4 of 6 short checks, missing arithmetic and Python.",
      "M5 Max · 36 ГБ · Один прогон на 64 токена: 150,2 ток/с против 48,1 у BF16. Пик памяти MLX: 2,49 против 8,11 ГБ. Обе версии прошли 4 из 6 коротких проверок, не справились с арифметикой и Python."),
    links: [[t("Download ZUN Q4", "Скачать ZUN Q4"), hf + "neshtat/Qwen3-4B-Instruct-2507-ZUN-MLX-Q4"],
            [source + " · BF16", hf + "Qwen/Qwen3-4B-Instruct-2507"]]
  },
  {
    name: "Qwen3 8B", variant: "ZUN Q4 / NESHTAT", type: "MLX", size: 4.608,
    context: 40, speed: 87.6, status: "Hugging Face",
    note: t("NESHTAT converted Qwen3 8B to MLX-LM using 4-bit affine quantization in groups of 64. The configuration allows 40,960 tokens. We tested short prompts with thinking disabled.",
      "NESHTAT преобразовала Qwen3 8B в формат MLX-LM: 4 бита, группы по 64. В конфигурации указано 40 960 токенов. Проверяли короткие запросы без рассуждений."),
    result: t("M5 Max · 36 GB · 87.6 tok/s in one 64-token run. In a separate test, 8B Q4 passed 20 of 30 short instructions and peaked at 4.95 GB in MLX. Three responses reached the 64-token limit.",
      "M5 Max · 36 ГБ · В одном прогоне на 64 токена — 87,6 ток/с. В отдельном тесте 8B Q4 выполнила 20 из 30 коротких инструкций. Пик памяти MLX — 4,95 ГБ. Три ответа достигли лимита в 64 токена."),
    links: [[t("Download 8B ZUN Q4", "Скачать 8B ZUN Q4"), hf + "neshtat/Qwen3-8B-ZUN-MLX-Q4"],
            [source + " · BF16", hf + "Qwen/Qwen3-8B"]]
  },
  {
    name: "Neutrino-2", variant: "26.4B · Fermion Research", type: "Fermion", size: 4.842,
    context: 128, speed: 88.7, status: t("External CLI", "Отдельный CLI"),
    note: t("Mac weights only. Optional Draft v4 adds 138 MB. Tested in a standalone Fermion 0.3.46 session, not in the ZUN download.",
      "Размер указан для основных весов Mac. Draft v4 добавляет 138 МБ. Проверено отдельно через Fermion 0.3.46, не в публичной сборке ZUN."),
    result: t("M5 Max · 36 GB · Draft v4, original weights, one 64-token run per window: 88.7 tok/s at 32K, 84.6 at 64K, 83.6 at 128K. Short prompts only; the windows were not filled.",
      "M5 Max · 36 ГБ · Оригинал с Draft v4, по одному прогону на 64 токена: 88,7 ток/с при 32K, 84,6 при 64K, 83,6 при 128K. Запросы короткие, без заполнения окна."),
    links: [[source, hf + "FermionResearch/Neutrino-2"], ["Draft v4", hf + "FermionResearch/Neutrino-2-Draft"]]
  },
  {
    name: "Qwen4 35B A3B", variant: "Mirai-M · Metal", type: "Mirai-M", size: 31.407,
    context: 128, status: launch,
    note: t("Standard 128K profile. Requires macOS 27+, 32 GiB of RAM, 22 GiB available at launch and 34 GB of disk space. Memory use grows with the chat.",
      "Стандартный режим 128K. Требования: macOS 27+, 32 ГиБ памяти, из них 22 ГиБ доступны при запуске, 34 ГБ на диске. Расход памяти растёт по мере диалога."),
    links: [[t("Install ZUN", "Установить ZUN"), home + "#start"], [memory, home + "#memory"]]
  },
  ...[["0.6", 639446688], ["1.7", 1834426016], ["4", 2497280256],
      ["8", 5027783488], ["14", 9001752960], ["32", 19762149024]].map(([scale, bytes], index) => ({
    name: `Qwen3 ${scale}B`, variant: `Qwen · ${index < 2 ? "Q8_0" : "Q4_K_M"}`,
    type: "GGUF", size: bytes / 1e9, context: 32, status: launch,
    note: t("Smart Select offers this Qwen file in ZUN. The planner estimates windows from 4K to 32K depending on available memory. No speed measurement for this file here.",
      "Этот файл Qwen доступен через Smart Select в ZUN. Калькулятор оценивает окна от 4K до 32K в зависимости от доступной памяти. Скорость этой сборки не измеряли."),
    links: [[source, hf + `Qwen/Qwen3-${scale}B-GGUF`], [memory, home + "#memory"]]
  }))
];

const get = id => document.getElementById(id);
function node(tag, text) {
  const el = document.createElement(tag);
  if (text !== undefined) el.textContent = text;
  return el;
}
const columns = ru ? ["Модель", "Формат", "Веса", "Окно до", "M5 Max · ток/с", "Доступность"]
  : ["Model", "Format", "Weights", "Context up to", "M5 Max · tok/s", "Availability"];
document.querySelector(".head").append(...columns.map(c => node("span", c)));
function entry(row) {
  const item = node("details");
  const summary = node("summary");
  summary.className = "grid";
  const title = node("span");
  title.append(node("strong", row.name), node("small", row.variant));
  summary.append(title);
  const size = row.size.toFixed(2).replace(".", t(".", ",")) + t(" GB", " ГБ");
  const speed = row.speed ? row.speed.toFixed(1).replace(".", t(".", ",")) : "—";
  [row.type, size, row.context + "K", speed, row.status].forEach((value, i) => {
    const cell = node("span");
    cell.append(node("i", columns[i + 1]), value);
    summary.append(cell);
  });
  const info = node("div");
  info.className = "info";
  info.append(node("p", row.note));
  if (row.result) info.append(node("p", row.result));
  for (const [label, url] of row.links) {
    const link = node("a", label);
    link.href = url;
    info.append(link);
  }
  item.append(summary, info);
  return item;
}

const query = get("query"), sort = get("sort"), reset = get("reset");
query.placeholder = t("Find a model", "Поиск модели");
query.setAttribute("aria-label", query.placeholder);
sort.setAttribute("aria-label", t("Sort by", "Сортировка"));
sort.add(new Option(t("Featured", "Рекомендуемые"), "default"));
sort.add(new Option(t("Smallest first", "Сначала лёгкие"), "size"));
sort.add(new Option(t("Longest context", "По контексту"), "context"));
reset.textContent = t("Reset filters", "Сбросить фильтры");
let type = "";
function render() {
  const needle = query.value.trim().toLowerCase();
  const matches = rows.filter(r => (!type || r.type === type) &&
    `${r.name} ${r.variant} ${r.type}`.toLowerCase().includes(needle));
  if (sort.value === "size") matches.sort((a,b) => a.size - b.size);
  if (sort.value === "context") matches.sort((a,b) => b.context - a.context);
  get("list").replaceChildren(...matches.map(entry));
  get("count").textContent = matches.length
    ? t(`Showing ${matches.length} of ${rows.length}`, `Показано ${matches.length} из ${rows.length}`)
    : t("No matches", "Ничего не найдено");
  for (const button of get("types").children) button.setAttribute("aria-pressed", button.value === type);
  reset.hidden = !needle && !type && sort.value === "default";
}
for (const value of ["", ...new Set(rows.map(r => r.type))]) {
  const button = node("button", value || t("All", "Все"));
  button.value = value;
  button.onclick = () => { type = value; render(); };
  get("types").append(button);
}
query.oninput = sort.onchange = render;
reset.onclick = () => {
  type = query.value = "";
  sort.selectedIndex = 0;
  render();
  query.focus();
};
render();
document.querySelector(".controls").hidden = false;
