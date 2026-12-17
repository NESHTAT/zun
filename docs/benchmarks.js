{
  // Aggregates only. Order: mode, input, output, runs, decode, prefill, peak footprint GiB, TTFT ms.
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
  const russian = document.documentElement.lang === "ru";
  const text = (en, ru) => russian ? ru : en;
  const number = (value, decimals = 0) => value.toLocaleString(document.documentElement.lang, {
    minimumFractionDigits: decimals, maximumFractionDigits: decimals,
  });
  const model = document.querySelector("#model");
  const length = document.querySelector("#length");
  const speed = text("tok/s", "ток/с");
  const memory = text("GiB", "ГиБ");
  const ms = text("ms", "мс");
  const [mode, input, output, runs, decode, prefill, footprint, ttft] = series.inkling[0];
  const sample = document.querySelector("#sample dl");
  for (const [label, value] of [
    [text("Mode", "Режим"), mode],
    [text("Requests", "Запросы"), runs],
    [text("Input", "Вход"), number(input)],
    [text("Output", "Выход"), number(output)],
    ["Prefill", `${number(prefill, 1)} ${speed}`],
    ["Decode", `${number(decode, 1)} ${speed}`],
    ["TTFT", `${number(ttft)} ${ms}`],
    [text("Footprint", "Память"), `${number(footprint, 2)} ${memory}`],
    [text("Context", "Контекст"), "4K"],
  ]) {
    const pair = document.createElement("div");
    const term = document.createElement("dt");
    const detail = document.createElement("dd");
    term.textContent = label;
    detail.textContent = value;
    pair.append(term, detail);
    sample.append(pair);
  }
  const columns = [
    text("Mode", "Режим"), text("In", "Вход"), text("Out", "Выход"), text("Runs", "Запросы"),
    `Decode, ${speed}`, `Prefill, ${speed}`, `Footprint, ${memory}`, `TTFT, ${ms}`,
  ];
  const element = (tag, content) => {
    const node = document.createElement(tag);
    node.textContent = content;
    return node;
  };
  // Each strand represents one observation in the aggregate, not a token rate.
  const requests = Object.entries(series).flatMap(([name, rows]) =>
    rows.flatMap(([mode, input, , count]) => Array.from({length: count}, () => ({name, input, mode}))));
  document.querySelector("#run-count").textContent = requests.length;
  document.querySelector("#model-count").textContent = Object.keys(series).length;
  const flow = document.querySelector("#flow");
  function svg(tag, attrs, value = "") {
    const node = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (const [key, val] of Object.entries(attrs)) node.setAttribute(key, val);
    node.textContent = value;
    flow.append(node);
    return node;
  }
  function drawFlow() {
    const width = flow.clientWidth;
    const height = flow.clientHeight;
    if (!width || !height) return;
    flow.replaceChildren();
    const pad = width < 550 ? 50 : 81;
    const middle = width / 2;
    const step = (height - 110) / requests.length;
    const labels = [];
    for (const key of ["name", "input", "mode"]) {
      const groups = [...new Set(requests.map(item => item[key]))];
      if (key === "input") groups.sort((a,b) => a - b);
      const gap = 90 / (groups.length - 1);
      let top = 10;
      for (const group of groups) {
        const members = requests.filter(item => item[key] === group);
        const size = members.length * step;
        members.forEach((item, i) => { item[`${key}Y`] = top + (i + .5) * step; });
        const title = key === "input" ? (group % 1024 ? number(group) : `${group / 1024}K`)
          : ({qwen4: "Qwen4", inkling: "Inkling"}[group] || group);
        labels.push({key, title, top, size});
        top += size + gap;
      }
    }
    const a = pad, b = middle - pad / 2, c = middle + pad / 2, d = width - pad;
    const bend = (b - a) * .5;
    for (const item of requests) {
      const {nameY: y, inputY: z, modeY: t} = item;
      const active = item.name === model.value && item.input === Number(length.value);
      svg("path", {
        d:`M${a} ${y} C${a+bend} ${y} ${b-bend} ${z} ${b} ${z} M${c} ${z} C${c+bend} ${z} ${d-bend} ${t} ${d} ${t}`,
        stroke: active ? "#a5e5e3" : "#4d5364", "stroke-width": active ? 1.65 : .8, fill:"none",
      });
    }
    for (const {key, title, top, size} of labels) {
      const x = {name:a-8, input:middle, mode:d+8}[key];
      svg("text", {x, y:top + size/2 + 4, "text-anchor":{name:"end",input:"middle",mode:"start"}[key]}, title);
      for (const col of {name:[a], input:[b,c], mode:[d]}[key]) {
        svg("rect", {x:col-2, y:top, width:4, height:Math.max(size,4)});
      }
    }
  }
  new ResizeObserver(drawFlow).observe(flow);
  const heading = document.querySelector("#columns").insertRow();
  for (const column of columns) heading.append(element("th", column));

  function draw() {
    drawFlow();
    const data = series[model.value];
    const rows = data.filter(row => row[1] === Number(length.value));
    const charts = document.querySelector("#charts");
    charts.replaceChildren();
    const labels = [text("Generation", "Генерация"), text("Prompt processing", "Обработка входа"), text("Memory footprint", "Память процесса")];
    labels.forEach((label, index) => {
      const metric = index + 4;
      const digits = index === 2 ? 2 : 1;
      const card = document.createElement("article");
      const value = element("div", number(rows[0][metric], digits));
      value.append(element("span", ` ${index === 2 ? memory : speed}`));
      const caption = element("div", label);
      if (rows.length > 1) caption.append(element("small", index === 2 ? text("Lower ↓", "Меньше ↓") : text("Higher ↑", "Больше ↑")));
      card.append(value, caption);
      const max = Math.max(...rows.map(row => row[metric]));
      for (const row of rows) {
        const line = element("div", row[0]);
        const track = document.createElement("div");
        const bar = document.createElement("div");
        bar.style.width = `${100 * row[metric] / max}%`;
        track.append(bar);
        line.append(track, element("span", number(row[metric], digits)));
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
    const inputs = new Set(data.map(row => row[1]));
    length.replaceChildren();
    for (const n of inputs) length.add(new Option(qwen ? `${n / 1024}K` : number(n), n));
    length.value = qwen ? "4096" : "3870";
    document.querySelector("#length-label").hidden = inputs.size === 1;
    document.querySelector("#method").textContent = qwen
      ? text("Uncensored · Synthetic counting task, 64 tokens out. DFlash vs. plain decoding. These rates don’t represent everyday chat.",
             "Uncensored · Синтетическая задача на счёт, 64 токена на выходе. DFlash и обычная генерация (Plain). Для диалогов скорость будет другой.")
      : text("Uncensored · One Eco run: 3,870 input and 128 output tokens. No speculative decoding.",
             "Uncensored · Один замер Eco: 3 870 токенов на входе и 128 на выходе. Без спекулятивной генерации.");
    document.querySelector("#conditions").textContent = qwen
      ? text("ZUN bench, runtime 0.7.14. Repeated padding, then a request to count from 1 to 100. Temperature 0, reasoning off. The 32K samples span two warmed processes per mode. Incomplete 64K runs are excluded.",
             "ZUN bench, движок 0.7.14. После повторяющегося текста — просьба считать от 1 до 100. Температура 0, рассуждения отключены. Замеры 32K объединены из двух прогретых процессов на режим. Незавершённые серии 64K исключены.")
      : text("Experimental ZUN engine, 4K context. One observation only. The workload differs from the Qwen4 test.",
             "Экспериментальная сборка ZUN, контекст 4K. Только одно наблюдение. Нагрузка отличается от теста Qwen4.");
    const csv = ["model,device,ram_gib,mode,input_tokens,output_tokens,runs,decode_tps,prefill_tps,footprint_gib,ttft_ms",
      ...data.map(row => [model.selectedOptions[0].text + " Uncensored", "MacBook Pro M5 Max 18 CPU 32 GPU", 36, ...row].join(","))];
    const link = document.querySelector("#download-stats");
    link.download = `zun-${model.value}-m5-max.csv`;
    link.href = `data:text/csv;charset=utf-8,${encodeURIComponent(csv.join("\r\n"))}`;
    draw();
  }
  model.addEventListener("change", selectModel);
  length.addEventListener("change", draw);
  selectModel();
}
