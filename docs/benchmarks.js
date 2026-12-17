{
  // Mode, input, output, runs, decode, prefill, peak footprint (GiB), TTFT (ms).
  const series = {
    qwen4: [
      ["DFlash", 1024, 64, 5, 359.4, 4799.3, 20.76, 220],
      ["Plain", 1024, 64, 5, 71.4, 3472.6, 20.58, 299],
      ["DFlash", 4096, 64, 5, 270.6, 3046.6, 21.25, 1356],
      ["Plain", 4096, 64, 5, 64.3, 3211.6, 20.93, 1284],
      ["DFlash", 8192, 64, 5, 270.9, 3137.1, 21.44, 2634],
      ["Plain", 8192, 64, 5, 65.8, 3327.3, 21.00, 2472],
      ["DFlash", 16384, 64, 5, 257.5, 3093.0, 21.44, 5331],
      ["Plain", 16384, 64, 5, 78.2, 3544.8, 21.02, 4640],
      ["DFlash", 32768, 64, 6, 211.1, 2971.0, 21.65, 11070],
      ["Plain", 32768, 64, 5, 77.1, 3685.3, 21.20, 8918],
    ],
    inkling: [["Eco", 3870, 128, 1, 42.4, 621.3, 14.94, 6350]],
  };
  const text = (en, russian) => ru ? russian : en;
  const number = (value, decimals = 0) => value.toLocaleString(document.documentElement.lang, {
    minimumFractionDigits: decimals, maximumFractionDigits: decimals,
  });
  const filters = document.querySelector("#benchmarks .filters");
  const model = filters.elements.namedItem("model");
  const lengths = document.querySelector("#length");
  for (const n of new Set(series.qwen4.map(row => row[1]))) {
    const option = document.createElement("input");
    option.type = "radio";
    option.name = "tokens";
    option.value = n;
    option.defaultChecked = n === 4096;
    const label = document.createElement("label");
    label.append(option, element("span", `${n / 1024}K`));
    lengths.append(label);
  }
  const speed = text("tok/s", "ток/с");
  const ms = text("ms", "мс");
  const columns = [
    text("Mode", "Режим"), text("In", "Вход"), text("Out", "Выход"), text("Runs", "Запросы"),
    `Decode, ${speed}`, `Prefill, ${speed}`, `Footprint, ${unit}`, `TTFT, ${ms}`,
  ];
  function element(tag, value) {
    const node = document.createElement(tag);
    node.textContent = value;
    return node;
  }
  const heading = document.querySelector("#columns").insertRow();
  for (const column of columns) heading.append(element("th", column));

  function draw() {
    const data = series[model.value];
    const rows = data.length === 1 ? data : data.filter(row => row[1] === Number(filters.elements.tokens.value));
    const charts = document.querySelector("#charts");
    charts.replaceChildren();
    const labels = [text("Generation", "Генерация"), text("Prompt processing", "Обработка входа"), text("Memory footprint", "Память процесса")];
    labels.forEach((label, index) => {
      const metric = index + 4;
      const digits = index === 2 ? 2 : 1;
      const card = document.createElement("article");
      const value = element("strong", number(rows[0][metric], digits));
      value.append(element("small", ` ${index === 2 ? unit : speed}`));
      card.append(value, element("p", label));
      const max = Math.max(...rows.map(row => row[metric]));
      for (const row of rows) {
        const line = element("div", row[0]);
        const bar = document.createElement("i");
        bar.style.width = `${100 * row[metric] / max}%`;
        line.append(bar, element("span", number(row[metric], digits)));
        card.append(line);
      }
      charts.append(card);
    });
    document.querySelector("#latency").textContent = text("Time to first token: ", "До первого токена: ") +
      rows.map(row => `${row[0]} ${number(row[7])} ${ms}`).join(" · ");
    const tbody = document.querySelector("#measurements");
    tbody.replaceChildren();
    for (const row of data) {
      const tr = tbody.insertRow();
      tr.classList.toggle("selected", rows.includes(row));
      row.forEach((v, i) => { tr.insertCell().textContent = i === 0 ? v : number(v, [0,0,0,0,1,1,2,0][i]); });
    }
  }

  function selectModel() {
    const qwen = model.value === "qwen4";
    const data = series[model.value];
    document.querySelector("#length-label").hidden = !qwen;
    document.querySelector("#method").textContent = qwen
      ? text("Uncensored · Synthetic counting task, 64 tokens out. DFlash vs. plain decoding. These rates don’t represent everyday chat.",
             "Uncensored · Задача на счёт, 64 токена на выходе. DFlash и обычная генерация (Plain). Для диалогов скорость будет другой.")
      : text("Uncensored · One Eco run: 3,870 input and 128 output tokens. No speculative decoding.",
             "Uncensored · Один замер Eco: 3 870 токенов на входе и 128 на выходе. Без спекулятивной генерации.");
    document.querySelector("#conditions").textContent = qwen
      ? text("Qwen4 Uncensored · ZUN Q4 uses INT4 for the routed expert projections and INT8 for some other matrices. ZUN bench, runtime 0.7.14. Repeated padding, then a request to count from 1 to 100. Temperature 0, reasoning off. The 32K samples span two warmed processes per mode. Incomplete 64K runs are excluded.",
             "В сборке Qwen4 Uncensored · ZUN Q4 проекции экспертов используют INT4, часть других матриц — INT8. ZUN bench, движок 0.7.14. После повторяющегося текста — просьба считать от 1 до 100. Температура 0, рассуждения отключены. Замеры 32K объединены из двух прогретых процессов на режим. Незавершённые серии 64K исключены.")
      : text("Experimental ZUN engine, 4K context. One observation only. The workload differs from the Qwen4 test.",
             "Экспериментальная сборка ZUN, контекст 4K. Только одно наблюдение. Нагрузка отличается от теста Qwen4.");
    const csv = ["model,device,ram_gib,mode,input_tokens,output_tokens,runs,decode_tps,prefill_tps,footprint_gib,ttft_ms",
      ...data.map(row => [qwen ? "Qwen4 35B A3B · ZUN Q4 Uncensored" : "Inkling 2 Mini · ZUN Q4 Uncensored", "MacBook Pro M5 Max 18 CPU 32 GPU", 36, ...row].join(","))];
    const link = document.querySelector("#download-stats");
    link.download = `zun-${model.value}-m5-max.csv`;
    link.href = `data:text/csv;charset=utf-8,${encodeURIComponent(csv.join("\r\n"))}`;
    draw();
  }
  document.querySelector("#model").addEventListener("change", selectModel);
  lengths.addEventListener("change", draw);
  selectModel();
  initPlanner(series, (name, tokens) => {
    model.value = name;
    if (name === "qwen4") filters.elements.tokens.value = tokens;
    selectModel();
  });
}
