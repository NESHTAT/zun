function initPlanner(series, showResults) {
  const get = id => document.getElementById(id);
  const form = get("mac");
  const ram = get("ram");
  const available = get("available");
  const t = (en, russian) => ru ? russian : en;
  const decimal = (n, digits) => n.toFixed(digits).replace(".", ru ? "," : ".");
  const size = n => `${decimal(n, 2)} ${unit}`;
  const gib = 2 ** 30;
  const weights = 14966223860 / gib;
  const reserve = 3;
  let selectedModel;
  let requested = available.valueAsNumber;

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
  options("generation", ["M1", "M2", "M3", "M4", "M5"], "M5");
  options("variant", ["Base", "Pro", "Max", "Ultra"], "Max", [t("Base", "База"), "Pro", "Max", "Ultra"]);
  options("context", [4, 8, 16, 32], 4, ["4K", "8K", "16K", "32K"]);
  options("priority", ["quiet", "balance", "speed"], "balance",
    [t("Quiet", "Тишина"), t("Balance", "Баланс"), t("Speed", "Скорость")]);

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

  function update() {
    const valid = ram.validity.valid;
    document.querySelector(".result").hidden = !valid;
    get("ram-error").hidden = valid;
    if (!valid) return;
    const {generation, variant, context, priority} = form.elements;
    const chip = generation.value + (variant.value === "Base" ? "" : ` ${variant.value}`);
    const total = ram.valueAsNumber;
    available.max = total;
    available.value = Math.min(requested, total);
    const budget = available.valueAsNumber;
    const tokens = Number(context.value) * 1024;
    get("amount").value = `${budget} ${unit}`;
    get("bytes").textContent = budget * gib;
    get("machine").textContent = `${chip} / ${total} ${unit} / ${context.value}K`;

    // InklingLayout: each KV row contains two 1024-byte vectors and 16 FP16 scales.
    const cache = ((40 * (1024 + tokens) + 8 * 2 * tokens) * 2080 + 3833856) / gib;
    const required = weights + cache + reserve;
    const margin = budget - required;
    const status = margin < 0 ? t("short by", "не хватает") : t("left", "остаток");
    const basis = tokens === 4096 ? t("Estimate", "Расчёт") : t("Extrapolation", "Экстраполяция");
    const quiet = priority.value === "quiet";
    const speed = priority.value === "speed";
    const rows = series.qwen4.filter(row => row[1] === tokens);
    const candidates = rows.filter(row => row[6] <= budget);
    const rank = (a, b) => speed ? b[4] - a[4] : a[7] - b[7];
    const best = candidates.sort(rank)[0];
    const inkling = !best || (quiet && margin >= 0);
    selectedModel = inkling && tokens === 4096 ? "inkling" : "qwen4";
    const row = selectedModel === "inkling" ? series.inkling[0] : best || rows.sort(rank)[0];
    const title = get("recommendation");
    const reason = get("reason");
    if (inkling) {
      get("estimate").textContent = `${basis} · Inkling Q4 · ${size(required)} — ${status} ${size(Math.abs(margin))}`;
      breakdown([
        [t("Weights", "Веса"), weights, "#282a26"],
        [t("KV + history", "KV + история"), cache, "#ed6026"],
        [t("Reserve", "Резерв"), reserve, "#959b8e"],
        [t("Unallocated", "Остаток"), Math.max(0, margin), "#dee0d8"],
      ]);
    } else {
      get("estimate").textContent = t("Archived footprint vs. your budget", "Пик памяти в архивном тесте и ваш бюджет");
      breakdown([
        [`Qwen4 · ${best[0]}`, best[6], "#282a26"],
        [t("Difference", "Разница"), budget - best[6], "#ed6026"],
      ]);
    }
    if (margin < 0 && !best) {
      title.textContent = t("Budget too small", "Памяти не хватает");
      reason.textContent = t("Both the Inkling estimate and the Qwen4 test peak exceed your budget. Try a smaller model.",
        "Расчёт Inkling и пик памяти Qwen4 выше бюджета. Попробуйте модель меньшего размера.");
    } else if (inkling) {
      title.textContent = "Inkling 2 Mini · ZUN Q4";
      reason.textContent = quiet
        ? t("Start with the Eco profile as a reference. Noise was not measured.", "Ориентир — профиль Eco. Уровень шума не измерялся.")
        : t("Inkling fits the budget on paper. Both Qwen4 modes exceeded it in tests.", "По расчёту памяти хватает для Inkling. Оба режима Qwen4 в тестах превысили этот бюджет.");
      if (tokens !== 4096) reason.textContent += t(" Only 4K was tested for Inkling.", " Для Inkling проверяли только 4K.");
    } else {
      title.textContent = `Qwen4 35B A3B · ZUN Q4 · ${best[0]}`;
      reason.textContent = speed
        ? t("Highest archived generation rate among Qwen4 modes within budget.", "Самая быстрая генерация среди режимов Qwen4, уложившихся в бюджет в архивном тесте.")
        : t("Shortest wait for the first token among Qwen4 modes within budget.", "Минимальное время до первого токена среди режимов Qwen4, уложившихся в бюджет в архивном тесте.");
    }
    const source = chip === "M5 Max" && total === 36
      ? t("Archive", "Архив") : t("Other hardware · archive", "Другое устройство · архив");
    const name = selectedModel === "inkling" ? "Inkling Eco · 3 870" : `Qwen4 ${row[0]} · ${context.value}K`;
    get("reference").textContent = `${source} · M5 Max / 36 ${unit} · ${name} ${t("in", "на входе")} · ${decimal(row[4], 1)} ${t("tok/s", "ток/с")} · ${row[7]} ${t("ms to first token", "мс до первого токена")} · ${t("peak", "пик")} ${size(row[6])}`;
    if (selectedModel === "qwen4") get("reference").textContent += t(". Counting task, not chat.", ". Задача на счёт, не диалог.");
  }
  form.addEventListener("submit", event => event.preventDefault());
  available.addEventListener("input", () => { requested = available.valueAsNumber; });
  form.addEventListener("input", update);
  get("compare").addEventListener("click", () => showResults(selectedModel, Number(form.elements.context.value) * 1024));
  update();
}
