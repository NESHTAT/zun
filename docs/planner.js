function initPlanner(series, showResults) {
  const get = id => document.getElementById(id);
  const form = get("mac");
  const ram = get("ram");
  const available = get("available");
  const t = (en, russian) => ru ? russian : en;
  const decimal = (n, digits) => n.toFixed(digits).replace(".", ru ? "," : ".");
  const size = n => `${decimal(n, 2)} ${unit}`;
  const gib = 2 ** 30;
  const devices = {
    "MacBook Air": ["M1", "M2", "M3", "M4", "M5"],
    "MacBook Pro": ["M1", "M2", "M3", "M4", "M5"].flatMap(m => [m, `${m} Pro`, `${m} Max`]),
    "Mac mini": ["M1", "M2", "M2 Pro", "M4", "M4 Pro"],
    iMac: ["M1", "M3", "M4"],
    "Mac Studio": ["M1 Max", "M1 Ultra", "M2 Max", "M2 Ultra", "M3 Ultra", "M4 Max", "M5 Max"],
    "Mac Pro": ["M2 Ultra"],
  };
  const presets = {
    M1: [8, 16], M2: [8, 16, 24], M3: [8, 16, 24], M4: [16, 24, 32], M5: [16, 24, 32],
    "M1 Pro": [16, 32], "M2 Pro": [16, 32], "M3 Pro": [18, 36],
    "M4 Pro": [24, 48, 64], "M5 Pro": [24, 48, 64],
    "M1 Max": [32, 64], "M2 Max": [32, 64, 96], "M3 Max": [36, 48, 64, 96, 128],
    "M4 Max": [36, 48, 64, 128], "M5 Max": [36, 48, 64, 128],
    "M1 Ultra": [64, 128], "M2 Ultra": [64, 128, 192], "M3 Ultra": [96, 256, 512],
  };
  const device = get("device"), chip = get("chip");
  let selected, comparison;
  function element(tag, value) {
    const node = document.createElement(tag);
    node.textContent = value;
    return node;
  }
  function configure(changeDevice) {
    if (changeDevice) {
      const chips = devices[device.value];
      chip.replaceChildren(...chips.map(name => new Option(name, name)));
      chip.value = chips.at(-1);
    }
    const sizes = device.value === "MacBook Pro" && chip.value === "M4 Pro" ? [24, 48] : presets[chip.value];
    get("capacities").replaceChildren(...sizes.map(n => {
      const button = element("button", n);
      button.type = "button";
      button.onclick = () => { ram.value = n; ram.dispatchEvent(new Event("input", {bubbles:true})); };
      return button;
    }));
    ram.value = sizes[0];
  }
  configure(true);
  function options(id, values, initial, labels = values) {
    values.forEach((value, i) => {
      const radio = document.createElement("input");
      radio.type = "radio";
      radio.name = id;
      radio.value = value;
      radio.defaultChecked = value === initial;
      const label = document.createElement("label");
      const caption = document.createElement("span");
      caption.textContent = labels[i];
      label.append(radio, caption);
      get(id).append(label);
    });
  }
  options("context", [0, 4, 8, 16, 32], 0, [t("Auto", "Авто"), "4K", "8K", "16K", "32K"]);
  options("prompt-cache", [0, 256, 512, 1024], 0, [t("Off", "Выкл"), 256, 512, 1024]);

  function breakdown(parts) {
    const bar = document.querySelector(".distribution");
    const list = get("parts");
    bar.replaceChildren();
    list.replaceChildren();
    for (const [label, value, color] of parts) {
      const segment = document.createElement("span");
      segment.style.flex = value;
      segment.style.background = color;
      const term = document.createElement("dt");
      term.style.setProperty("--key", color);
      term.textContent = label;
      const amount = document.createElement("dd");
      amount.textContent = size(value);
      bar.append(segment);
      list.append(term, amount);
    }
  }

  // SmartSelect.candidates: scale, exact GGUF bytes, transformer layers.
  const files = [
    ["0.6", 639446688, 28], ["1.7", 1834426016, 28], ["4", 2497280256, 36],
    ["8", 5027783488, 36], ["14", 9001752960, 40], ["32", 19762149024, 64],
  ];
  const tokens = n => (n * 1024).toLocaleString(ru ? "ru-RU" : "en-US");
  const inkling = "Inkling 2 Mini";
  const mirai = "Qwen4 35B A3B";
  function plans(budget) {
    const cache = Number(form.elements["prompt-cache"].value) / 1024;
    const fixed = Number(form.elements.context.value);
    const rows = files.map(([scale, bytes, layers], i) => {
      const weights = bytes / gib;
      const perK = 1024 * layers * 8 * 256 * 2 / gib;
      const need = k => weights + 5 + (k - 4) * perK + cache;
      const k = fixed || [32, 16, 8].find(n => need(n) + 1 <= budget) || 4;
      return {name: `Qwen3 ${scale}B`, type: i < 2 ? "Q8_0" : "Q4_K_M",
        weights, k, cache, kv: k * perK, required: need(k), reserve: 5 - 4 * perK};
    });
    const peak = size(series.qwen4.find(r => r[0] === "DFlash" && r[1] === 4096)[6]);
    rows.push({name: mirai, type: "Mirai-M · Preview", k: 128, required: 22,
      blocked: ram.valueAsNumber < 32, note: t(`macOS 27+ · 32 GiB RAM · 34 GB disk. Dynamic prefix cache. Earlier Qwen4 test (M5 Max, DFlash, 4K input): ${peak} peak, not a 128K estimate.`,
        `macOS 27+ · от 32 ГиБ памяти · 34 ГБ на диске. Кеш префиксов динамический. Архивный тест Qwen4 (M5 Max, DFlash, вход 4K): пик ${peak}. Это не оценка для 128K.`)});
    const weights = 14966223860 / gib, kv = 562298880 / gib, reserve = 3 + 3833856 / gib;
    rows.push({name: inkling, type: "ZUN Q4 · CLI", weights, k: 4, kv, reserve,
      required: weights + kv + reserve, note: t("Experimental CLI plan, including history.", "Экспериментальный расчёт CLI с учётом истории.")});
    for (const row of rows) row.fits = !row.blocked && row.required <= budget;
    return rows;
  }

  const headings = [t("Model", "Модель"), t("Context", "Контекст"), t("KV cache", "KV-кеш"),
    t("Memory", "Память"), t("Status", "Статус")];
  const list = get("fit-list");
  const header = element("div", "");
  header.append(...headings.map(label => element("span", label)));
  list.append(header);
  const buttons = plans(0).map(row => {
    const button = element("button", "");
    button.type = "button";
    button.append(...headings.map(label => {
      const span = element("span", "");
      span.dataset.caption = label;
      return span;
    }));
    button.onclick = () => {
      selected = row.name;
      comparison = null;
      update();
      get("machine").scrollIntoView({block: "start"});
    };
    list.append(button);
    return button;
  });
  let current;
  function update(event) {
    const input = event?.target;
    if (input) comparison = null;
    if (input === device || input === chip) configure(input === device);
    const valid = ram.validity.valid;
    document.querySelector(".result").hidden = get("models-fit").hidden = !valid;
    get("ram-error").hidden = valid;
    get("optimize").disabled = !valid;
    if (!valid) return;
    const total = ram.valueAsNumber;
    available.max = total;
    if ([ram, device, chip].includes(input)) {
      available.value = Math.round(total * 2 / 3);
      selected = null;
    }
    for (const b of get("capacities").children) b.setAttribute("aria-pressed", Number(b.textContent) === total);
    const budget = available.valueAsNumber;
    get("amount").value = `${budget} ${unit}`;
    get("bytes").textContent = budget * gib;
    const rows = plans(budget);
    const gguf = rows.slice(0, files.length);
    current = rows.find(row => row.name === selected) ||
      gguf.findLast(row => row.required + 1 <= budget) || gguf.findLast(row => row.fits) || rows[0];
    const count = rows.filter(row => row.fits).length;
    get("fit-count").textContent = t(`Within memory budget: ${count} of ${rows.length}`, `По памяти подходят: ${count} из ${rows.length}`);
    const status = row => row.blocked ? t("32 GiB RAM min.", "От 32 ГиБ ОЗУ") : row.fits ?
      t("Fits", "Подходит") : `+${size(Math.ceil((row.required - budget) * 100) / 100)}`;
    rows.forEach((row, i) => {
      const b = buttons[i];
      b.setAttribute("aria-pressed", row === current);
      b.classList.toggle("fits", row.fits);
      const values = [row.name, `${row.k}K`, row.kv ? size(row.kv) : t("Dynamic", "Динамич."), size(row.required), status(row)];
      values.forEach((v, j) => { b.children[j].textContent = v; });
      b.firstChild.append(element("small", row.type));
      b.setAttribute("aria-label", values.map((v, j) => `${headings[j]}: ${v}`).join(", "));
    });
    const {name, type, k, kv, cache, weights, reserve, required, note} = current;
    get("machine").textContent = `${device.value} · ${chip.value} · ${total} ${unit}`;
    get("recommendation").textContent = name;
    const margin = budget - required;
    const result = current.blocked ? status(current) : margin < 0 ?
      t(`Short by ${status(current).slice(1)}`, `Не хватает ${status(current).slice(1)}`) :
      t(`${size(margin)} left`, `Останется ${size(margin)}`);
    get("reason").textContent = `${type} · ${result}`;
    const metrics = [[t("Tokens", "Токенов"), tokens(k)], [t("KV cache", "KV-кеш"), kv ? size(kv) : "—"],
      [t("Required", "Нужно"), size(required)]];
    get("metrics").replaceChildren(...metrics.map(([key, value]) => {
      const cell = element("div", key);
      cell.append(element("strong", value));
      return cell;
    }));
    get("estimate").textContent = t(`Memory budget · ${budget} ${unit}`, `Доступно для ZUN · ${budget} ${unit}`);
    const parts = weights ? [
      [t("Weights", "Веса"), weights, "#282a26"], ["KV", kv, "#ed6026"],
      [t("Overhead & reserve", "Служебная память и резерв"), reserve, "#959b8e"],
    ] : [[t("Launch threshold", "Порог запуска"), required, "#282a26"]];
    if (cache) parts.push([t("Prompt cache", "Кеш запросов"), cache, "#b78543"]);
    if (margin > 0) parts.push([t("Remaining", "Остаток"), margin, "#dee0d8"]);
    breakdown(parts);
    get("reference").textContent = note || t("Auto fits the longest context with headroom. The prompt cache is separate from KV.",
        "«Авто» выбирает самый длинный контекст с запасом памяти. Кеш запросов учитывается отдельно от KV.");
    if (comparison) {
      get("reference").replaceChildren(...[
        t("Before → after", "До → после"),
        `${t("Tokens", "Токены")}: ${tokens(comparison.k)} → ${tokens(k)}`,
        `KV: ${size(comparison.kv)} → ${size(kv)}`,
        `${t("Prompt cache", "Кеш запросов")}: ${size(comparison.cache)} → ${size(cache)}`,
        `${t("Total", "Всего")}: ${size(comparison.required)} → ${size(required)}`,
      ].map(line => element("span", line)));
    }
    get("compare").hidden = !note;
    get("optimize").disabled = !!note;
  }
  get("optimize").onclick = () => {
    comparison = current;
    selected = current.name;
    form.elements.context.value = "0";
    form.elements["prompt-cache"].value = "0";
    update();
    get("machine").scrollIntoView({block: "start"});
  };
  get("compare").onclick = () => showResults(current.name === inkling ? "inkling" : "qwen4", 4096);
  document.querySelector('#models a[href="#memory"]').onclick = () => {
    selected = inkling;
    comparison = null;
    update();
  };
  form.addEventListener("submit", event => event.preventDefault());
  form.addEventListener("input", update);
  update();
}
