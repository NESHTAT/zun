{
  const figure = document.getElementById("projection");
  const rows = document.getElementById("weight-rows");
  const cycle = document.getElementById("cycle");
  const calculation = document.getElementById("calculation");
  const network = document.getElementById("network");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  const russian = document.documentElement.lang === "ru";
  const input = [2, 1, 3, 4];
  const weights = [[1, -2, 3, 1], [2, 1, -1, 0], [-1, 2, 1, -2], [3, 0, -2, 1], [0, -1, 2, 2]];
  const number = n => String(n).replace("-", "−");
  const inputY = i => 70 + 70 * i;
  const outputY = i => 59 + 58 * i;
  const svg = (parent, tag, attributes) => {
    const node = document.createElementNS(network.namespaceURI, tag);
    for (const [key, value] of Object.entries(attributes)) node.setAttribute(key, value);
    parent.append(node);
    return node;
  };
  function neuron(x, y, value) {
    const node = svg(document.getElementById("neurons"), "g", { transform: `translate(${x} ${y})` });
    svg(node, "circle", { r: 21 });
    svg(node, "text", { y: 6 }).textContent = number(value);
    return node;
  }
  input.forEach((value, i) => neuron(54, inputY(i), value));
  const outputs = weights.map((row, i) => {
    const sum = row.reduce((total, w, j) => total + w * input[j], 0);
    const button = document.createElement("button");
    button.type = "button";
    button.setAttribute("aria-label", `${russian ? "Строка" : "Row"} ${i + 1}: ${row.join(", ")}`);
    rows.append(button);
    const wires = svg(document.getElementById("signals"), "g", {});
    row.forEach((w, j) => {
      const cell = document.createElement("span");
      cell.textContent = number(w);
      cell.style.setProperty("--density", Math.abs(w) * .052);
      button.append(cell);
      if (!w) return;
      const y = inputY(j), end = outputY(i);
      const d = `M75 ${y} C215 ${y} 265 ${end} 405 ${end}`;
      svg(document.getElementById("connections"), "path", { d });
      svg(wires, "path", { d });
      svg(wires, "path", { d, class: "pulse", pathLength: 100 });
    });
    button.addEventListener("click", () => { auto = false; select(i); sync(); });
    return { button, wires, node: neuron(426, outputY(i), sum), sum };
  });
  let selected = 0, auto = !reduced.matches, visible = false, timer;
  function select(index) {
    selected = index;
    outputs.forEach(({ button, wires, node }, i) => {
      button.setAttribute("aria-pressed", String(i === index));
      wires.style.display = i === index ? "" : "none";
      node.classList.toggle("active", i === index);
    });
    const terms = weights[index].map((w, j) => {
      const op = w < 0 ? "−" : j ? "+" : "";
      return `${op}${j ? " " : ""}${Math.abs(w)}·${input[j]}`;
    });
    calculation.textContent = `y${"₁₂₃₄₅"[index]} = ${terms.join(" ")} = ${number(outputs[index].sum)}`;
  }
  function sync() {
    clearInterval(timer);
    const active = visible && auto && !document.hidden;
    figure.classList.toggle("cycling", active);
    if (active) timer = setInterval(() => select((selected + 1) % weights.length), 3000);
    cycle.textContent = auto ? (russian ? "Пауза" : "Pause") : (russian ? "Пуск" : "Play");
  }
  cycle.addEventListener("click", () => { auto = !auto; sync(); });
  reduced.addEventListener("change", () => { auto = !reduced.matches; sync(); });
  document.addEventListener("visibilitychange", sync);
  select(0);
  sync();
  figure.hidden = false;
  new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; sync(); }).observe(figure);
}
