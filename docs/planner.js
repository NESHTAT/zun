function initPlanner(series, showResults) {
  const get = id => document.getElementById(id);
  const form = get("mac");
  const capacities = get("capacities");
  let total;
  const available = get("available");
  const t = (en, russian) => ru ? russian : en;
  capacities.setAttribute("aria-label", t("Installed memory", "Объём памяти"));
  const decimal = (n, digits) => n.toFixed(digits).replace(".", ru ? "," : ".");
  const size = n => `${decimal(n, 2)} ${unit}`;
  const gib = 2 ** 30;
  const devices = {
    "MacBook Neo": ["A18 Pro"],
    "MacBook Air": ["M1", "M2", "M3", "M4", "M5"],
    "MacBook Pro": [...["M1", "M2", "M3", "M4", "M5"].flatMap(m => [m, `${m} Pro`, `${m} Max`]), "M6"],
    "Mac mini": ["M1", "M2", "M2 Pro", "M4", "M4 Pro", "M5 Pro", "M6"],
    iMac: ["M1", "M3", "M4", "M6"],
    "Mac Studio": ["M1 Max", "M1 Ultra", "M2 Max", "M2 Ultra", "M3 Ultra", "M4 Max", "M5 Max", "M5 Ultra"],
    "Mac Pro": ["M2 Ultra"],
  };
  const presets = {
    "A18 Pro": [8], M6: [16, 24, 32], "M5 Ultra": [96, 256, 512],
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
  function memoryOptions(name) {
    return device.value === "MacBook Pro" && name === "M4 Pro" ? [24, 48] : presets[name];
  }
  function configure(changeDevice) {
    if (changeDevice) {
      const chips = devices[device.value];
      chip.replaceChildren(...chips.map(name => new Option(name, name)));
      chip.value = device.value === "MacBook Pro" ? "M5 Max" : chips.at(-1);
    }
    const sizes = memoryOptions(chip.value);
    capacities.replaceChildren(...sizes.map(n => {
      const button = element("button", `${n} ${unit}`);
      button.type = "button";
      button.value = n;
      button.onclick = () => {
        if (total === n) return;
        total = n;
        capacities.dispatchEvent(new Event("input", {bubbles:true}));
      };
      return button;
    }));
    total = sizes[0];
    pickers.forEach(sync => sync());
  }
  const pickers = [device, chip].map(select => hardwarePicker(select, name => {
    if (select === chip) return `${memoryOptions(name).join(" · ")} ${unit}`;
    const names = devices[name];
    const generations = [...new Set(names.map(n => n.split(" ")[0]))];
    return names.length === 1 ? names[0] : generations.join(" · ");
  }));
  configure(true);
  options("ranking", ["scale", "context", "light"], "scale",
    [t("Larger model", "Модель крупнее"), t("Long chat", "Долгий чат"), t("Less RAM", "Меньше ОЗУ")]);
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
  options("prompt-cache", [0, "auto", 256, 512, 1024], 0, [t("Off", "Выкл"), t("Auto", "Авто"), 256, 512, 1024]);
  options("kv-format", ["fp16", "q8"], "fp16", ["FP16", "Q8_0 · β"]);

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
    const choice = form.elements["prompt-cache"].value;
    const fixedCache = choice === "auto" ? 0 : Number(choice) / 1024;
    // Choose context before allocating optional prompt state, as in GGUFModel.allocation.
    const cacheFor = base => choice === "auto" ?
      [1, 0.5, 0.25].find(limit => base + limit + 1 <= budget) || 0 : fixedCache;
    const fixed = Number(form.elements.context.value);
    const rows = files.map(([scale, bytes, layers], i) => {
      const weights = bytes / gib;
      const perK = 1024 * layers * 8 * 256 * 2 / gib;
      const need = k => weights + 5 + (k - 4) * perK;
      const k = fixed || [32, 16, 8].find(n => need(n) + fixedCache + 1 <= budget) || 4;
      const cache = cacheFor(need(k));
      return {name: `Qwen3 ${scale}B`, scale: Number(scale), type: i < 2 ? "Q8_0" : "Q4_K_M",
        weights, k, cache, kv: k * perK, required: need(k) + cache, reserve: 5 - 4 * perK};
    });
    rows.push({name: mirai, scale: 35, type: "Mirai-M · Preview", k: 128, required: 22,
      blocked: total < 32, note: t("Requires macOS 27+ and 34 GB of disk space. The cache grows with the conversation, so a full 128K chat may need more memory.",
        "Нужны macOS 27+ и 34 ГБ на диске. Кеш растёт по мере диалога, поэтому для полных 128K может потребоваться больше памяти.")});
    const weights = 14966223860 / gib, kv = 562298880 / gib, reserve = 3 + 3833856 / gib;
    rows.push({name: inkling, type: "ZUN Q4 · CLI", weights, k: 4, kv, reserve,
      required: weights + kv + reserve, note: t("Experimental CLI plan, including history.", "Экспериментальный расчёт CLI с учётом истории.")});
    // Q4_K_M bytes summed across every shard, FP16 K/V with head_dim 128.
    for (const [name, scale, bytes, layers, heads, repo] of [
      ["Qwen3 30B A3B", 30, 18556685824, 48, 4, "Qwen/Qwen3-30B-A3B-GGUF"],
      ["Llama 3.1 70B", 70, 42520398400, 80, 8, "bartowski/Meta-Llama-3.1-70B-Instruct-GGUF"],
      ["Qwen3 235B A22B", 235, 142154074176, 94, 4, "Qwen/Qwen3-235B-A22B-GGUF"],
      ["Qwen3 235B 2507", 235, 142154074880, 94, 4, "unsloth/Qwen3-235B-A22B-Instruct-2507-GGUF"],
      ["Qwen3 Coder 480B", 480, 290058826208, 62, 8, "unsloth/Qwen3-Coder-480B-A35B-Instruct-GGUF"],
    ]) {
      const weights = bytes / gib, perK = layers * heads * 512 * 1024 / gib;
      const k = fixed || [32, 16, 8].find(n => weights + n * perK + fixedCache + 6 <= budget) || 4;
      const kv = k * perK;
      const cache = cacheFor(weights + kv + 5);
      rows.push({name, scale, repo, type: t("Estimate", "Расчёт") + " · Q4_K_M", weights, kv, k, cache,
        reserve: 5, required: weights + kv + cache + 5,
        note: t("Estimate only: weights + full FP16 KV + prompt cache + 5 GiB reserve. Runtime support unverified.",
          "Только расчёт: веса + весь KV в FP16 + кеш запросов + 5 ГиБ резерва. Запуск в ZUN не проверен.")});
    }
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
    if (input?.name === "ranking") selected = null;
    if (input === device || input === chip) configure(input === device);
    available.max = total;
    if ([capacities, device, chip].includes(input)) {
      available.value = Math.round(total * 2 / 3);
      selected = null;
    }
    for (const b of capacities.children) b.setAttribute("aria-pressed", Number(b.value) === total);
    const budget = available.valueAsNumber;
    get("amount").value = `${budget} ${unit}`;
    get("system-share").textContent = t(`Leaving ${total - budget} ${unit} for macOS and apps. This is an estimate.`,
      `Для macOS и приложений оставляем ${total - budget} ${unit}. Это оценка.`);
    get("bytes").textContent = budget * gib;
    const rows = plans(budget);
    const visible = rows.filter(row => !row.repo || get("include-external").checked);
    const rank = get("ranking").querySelector(":checked").value;
    const top = visible.filter(row => row.fits && row.scale).sort((a, b) => {
      if (rank === "light") return a.required - b.required;
      if (rank === "context") return b.k - a.k || a.required - b.required;
      return b.scale - a.scale || a.required - b.required;
    }).slice(0, 3);
    current = visible.find(row => row.name === selected) || top[0] || rows[0];
    get("top-title").textContent = {scale: t("Largest models that fit", "Самые крупные модели"),
      context: t("Longest conversations", "Самые длинные диалоги"),
      light: t("Lowest memory use", "Минимум памяти")}[rank];
    get("top-models").replaceChildren(...top.map((row, i) => {
      const card = element("button", "");
      const badge = row.repo ? t("Estimate only", "Только расчёт") : row.name === mirai ? "macOS 27+" : "GGUF";
      card.append(element("small", `0${i+1} · ${badge}`), element("strong", row.name),
        element("span", `${row.k}K ${t("tokens", "токенов")} · ${size(row.required)}`));
      card.setAttribute("aria-pressed", row === current);
      card.onclick = () => buttons[rows.indexOf(row)].click();
      return card;
    }));
    if (!top.length) get("top-models").textContent = t("No chat model fits this budget.", "Для чата пока не хватает памяти.");
    const count = visible.filter(row => row.fits).length;
    get("fit-count").textContent = t(`Compare all models · ${count} of ${visible.length} fit in memory`, `Сравнить все модели · по памяти подходят ${count} из ${visible.length}`);
    const status = row => row.blocked ? t("32 GiB RAM min.", "От 32 ГиБ ОЗУ") : row.fits ?
      t("Fits", "Подходит") : `+${size(Math.ceil((row.required - budget) * 100) / 100)}`;
    const compact = !current.note && form.elements["kv-format"].value === "q8";
    // Each block of 32 values needs 32 bytes plus one FP16 scale.
    const tensorSize = row => compact && !row.note ? row.kv * 34 / 64 : row.kv;
    rows.forEach((row, i) => {
      const b = buttons[i];
      b.hidden = !visible.includes(row);
      b.setAttribute("aria-pressed", row === current);
      b.classList.toggle("fits", row.fits);
      const values = [row.name, `${row.k}K`, row.kv ? size(tensorSize(row)) : t("Dynamic", "Динамич."), size(row.required), status(row)];
      values.forEach((v, j) => { b.children[j].textContent = v; });
      b.firstChild.append(element("small", row.type));
      b.setAttribute("aria-label", values.map((v, j) => `${headings[j]}: ${v}`).join(", "));
    });
    const {name, type, k, kv, cache, weights, reserve, required, note} = current;
    get("machine").textContent = current.fits ? (current.repo ? t("Estimate only", "Только расчёт") :
      t("Fits in memory", "По памяти подходит")) : t("Not enough memory", "Не хватает памяти");
    get("machine").classList.toggle("short", !current.fits);
    get("recommendation").textContent = name;
    const margin = budget - required;
    const result = current.blocked ? status(current) : margin < 0 ?
      t(`Short by ${status(current).slice(1)}`, `Не хватает ${status(current).slice(1)}`) :
      t(`${size(margin)} left`, `Останется ${size(margin)}`);
    get("reason").textContent = !current.fits ? result + t(". Try a smaller model or free up memory.", ". Выберите модель поменьше или освободите память.") :
      name === mirai ? t("For long conversations and documents · macOS 27+", "Для длинных диалогов и документов · macOS 27+") :
      current.repo ? t("Not tested in ZUN", "Запуск в ZUN не проверен") :
      name === inkling ? t("Experimental command-line model", "Экспериментальная модель для терминала") :
      current.scale < 2 ? t("For short, simple questions", "Для коротких простых вопросов") :
      current.scale < 14 ? t("For everyday conversations and writing", "Для общения и работы с текстом") :
      t("For analysis and code", "Для анализа и кода");
    const metrics = [[t("Context", "Контекст"), `${k}K`],
      [name === mirai ? t("To start", "Для запуска") : t("Required", "Нужно"), size(required)],
      [margin < 0 ? t("Short by", "Не хватает") : t("Headroom", "Запас"), size(Math.abs(margin))]];
    get("metrics").replaceChildren(...metrics.map(([key, value]) => {
      const cell = element("div", key);
      cell.append(element("strong", value));
      return cell;
    }));
    get("estimate").textContent = t(`${tokens(k)} tokens for messages, history and reply`,
      `${tokens(k)} токенов на вопрос, историю и ответ`);
    const automatic = form.elements["prompt-cache"].value === "auto";
    get("cache-policy").hidden = !automatic;
    get("cache-policy").textContent = automatic && cache !== undefined ?
      t(`Auto: ${cache * 1024} MiB. Context comes first; enabling cache requires 1 GiB left over.`,
        `Авто: ${cache * 1024} МиБ. Сначала контекст, затем кеш с запасом 1 ГиБ.`) : "";
    get("kv-preview").hidden = !!note;
    const payload = tensorSize(current);
    get("kv-policy").textContent = compact ?
      t(`KV only: ${size(kv)} → ${size(payload)}. Experimental. Launch and ranking still use FP16.`,
        `Только KV: ${size(kv)} → ${size(payload)}. Эксперимент. Запуск и подбор по-прежнему рассчитаны для FP16.`) :
      !note ? t(`Estimated KV tensors: ${size(kv)}.`, `Оценка размера KV: ${size(kv)}.`) : "";
    const parts = weights ? [
      [t("Weights", "Веса"), weights, "#282a26"], [compact ? "KV Q8_0" : "KV", payload, "#ed6026"],
      [t("Overhead & reserve", "Служебная память и резерв"), reserve, "#959b8e"],
    ] : [[t("Launch threshold", "Порог запуска"), required, "#282a26"]];
    if (compact) parts.push([t("FP16 safety margin", "Запас до FP16"), kv - payload, "#818ab1"]);
    if (cache) parts.push([t("Prompt cache", "Кеш запросов"), cache, "#b78543"]);
    if (margin > 0) parts.push([t("Remaining", "Остаток"), margin, "#dee0d8"]);
    breakdown(parts);
    get("reference").textContent = note || t(`Download: ${size(weights)} · ${type}. KV cache for this conversation: ${size(payload)}.`,
      `Скачать: ${size(weights)} · ${type}. Кеш диалога (KV): ${size(payload)}.`);
    if (comparison) {
      get("reference").replaceChildren(...[
        t("Before → after", "До → после"),
        `${t("Tokens", "Токены")}: ${tokens(comparison.k)} → ${tokens(k)}`,
        `KV: ${size(tensorSize(comparison))} → ${size(payload)}`,
        `${t("Prompt cache", "Кеш запросов")}: ${size(comparison.cache)} → ${size(cache)}`,
        `${t("Total", "Всего")}: ${size(comparison.required)} → ${size(required)}`,
      ].map(line => element("span", line)));
    }
    if (current.repo) {
      const link = element("a", "Hugging Face ↗");
      link.href = `https://huggingface.co/${current.repo}`;
      get("reference").append(" ", link);
    }
    get("compare").hidden = !note || !!current.repo;
    get("advanced").hidden = !!note && !current.repo;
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
  get("models-fit").addEventListener("input", () => {
    selected = comparison = null;
    update();
  });
  update();
}

function hardwareIcon(name) {
  const paths = {
    laptop: "M4 17V6Q4 4 6 4H18Q20 4 20 6V17M2 17H22L20 20H4Z",
    iMac: "M3 4H21V17H3ZM3 14H21M12 17V20M8 20H16",
    "Mac mini": "M3 10Q3 8 5 8H19Q21 8 21 10V15Q21 17 19 17H5Q3 17 3 15ZM6 13H8M10 13H12M18 13H18.1",
    "Mac Studio": "M3 7Q3 5 5 5H19Q21 5 21 7V17Q21 19 19 19H5Q3 19 3 17ZM6 14H8M10 14H12M16 14H18",
    "Mac Pro": "M6 4H18V20H6ZM8 2V4M16 2V4M8 20V22M16 20V22M9 8H15M9 12H15M9 16H15",
    chip: "M5 5H19V19H5ZM9 9H15V15H9ZM9 2V5M15 2V5M9 19V22M15 19V22M2 9H5M2 15H5M19 9H22M19 15H22",
    arrow: "M6 9L12 15L18 9",
    check: "M5 12L10 17L19 7",
  };
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("aria-hidden", "true");
  const path = document.createElementNS(svg.namespaceURI, "path");
  path.setAttribute("d", paths[name] || paths.laptop);
  svg.append(path);
  return svg;
}

function hardwarePicker(select, detail) {
  const label = document.getElementById(`${select.id}-label`);
  const button = document.createElement("button");
  const list = document.createElement("div");
  button.type = "button";
  button.className = "picker";
  button.id = label.htmlFor = `${select.id}-picker`;
  list.id = `${select.id}-list`;
  list.className = "picker-list";
  button.setAttribute("role", "combobox");
  button.setAttribute("aria-controls", list.id);
  list.setAttribute("role", "listbox");
  for (const node of [button, list]) node.setAttribute("aria-labelledby", label.id);
  select.hidden = true;
  select.after(button, list);
  let active, prefix = "", typedAt = 0;
  const icon = value => hardwareIcon(select.id === "chip" ? "chip" : value);
  function close() {
    list.hidden = true;
    button.setAttribute("aria-expanded", "false");
    button.removeAttribute("aria-activedescendant");
    prefix = "";
  }
  function highlight(index) {
    active = Math.max(0, Math.min(index, list.children.length - 1));
    const row = list.children[active];
    list.querySelector(".active")?.classList.remove("active");
    row.classList.add("active");
    button.setAttribute("aria-activedescendant", row.id);
    if (row.offsetTop < list.scrollTop + 6) list.scrollTop = row.offsetTop - 6;
    if (row.offsetTop + row.offsetHeight > list.scrollTop + list.clientHeight - 6)
      list.scrollTop = row.offsetTop + row.offsetHeight - list.clientHeight + 6;
  }
  function choose(index) {
    close();
    button.focus({preventScroll:true});
    if (index === select.selectedIndex) return;
    select.selectedIndex = index;
    for (const type of ["input", "change"]) select.dispatchEvent(new Event(type, {bubbles:true}));
  }
  function open() {
    button.focus({preventScroll:true});
    const rect = button.getBoundingClientRect();
    const below = innerHeight - rect.bottom;
    const above = below < 434 && rect.top > below;
    list.classList.toggle("above", above);
    list.style.maxHeight = `${Math.min(414, (above ? rect.top : below) - 20)}px`;
    list.hidden = false;
    button.setAttribute("aria-expanded", "true");
    highlight(select.selectedIndex);
  }
  button.onclick = () => list.hidden ? open() : close();
  document.addEventListener("focusin", e => {
    if (!list.hidden && e.target !== button) close();
  });
  list.onmousedown = e => e.preventDefault();
  document.addEventListener("pointerdown", e => {
    if (!list.hidden && !list.contains(e.target) && !button.contains(e.target)) close();
  });
  button.onkeydown = e => {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    if (e.key === "Tab") return close();
    if (e.key === "Escape") { close(); return; }
    if (["Enter", " "].includes(e.key)) {
      e.preventDefault();
      if (!e.repeat) list.hidden ? open() : choose(active);
      return;
    }
    if (["ArrowDown", "ArrowUp", "Home", "End"].includes(e.key)) {
      e.preventDefault();
      if (list.hidden) open();
      highlight(e.key === "Home" ? 0 : e.key === "End" ? list.children.length - 1 :
        active + (e.key === "ArrowDown" ? 1 : -1));
    } else if (e.key.length === 1) {
      if (list.hidden) open();
      prefix = (e.timeStamp - typedAt < 800 ? prefix : "") + e.key.toLowerCase();
      typedAt = e.timeStamp;
      const i = [...select.options].findIndex(o => o.value.toLowerCase().startsWith(prefix));
      if (i >= 0) highlight(i);
    }
  };
  return () => {
    close();
    const name = document.createElement("span");
    name.textContent = select.value;
    button.replaceChildren(icon(select.value), name, hardwareIcon("arrow"));
    list.replaceChildren(...[...select.options].map(({value, selected}, i) => {
      const row = document.createElement("div");
      row.id = `${list.id}-${i}`;
      row.setAttribute("role", "option");
      row.setAttribute("aria-selected", selected);
      const title = document.createElement("span");
      title.textContent = value;
      const hint = document.createElement("small");
      hint.textContent = detail(value);
      row.append(icon(value), title, hint);
      if (selected) row.append(hardwareIcon("check"));
      row.onclick = () => choose(i);
      return row;
    }));
  };
}
