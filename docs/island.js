{
  // Isometric diagram: two readers address the same mapped pages.
  const scene = document.getElementById("island");
  const paper = scene.querySelector("svg");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  function add(parent, tag, attrs) {
    const node = document.createElementNS(paper.namespaceURI, tag);
    for (const [name, value] of Object.entries(attrs)) node.setAttribute(name, value);
    parent.append(node);
    return node;
  }
  function group(x, y, name) {
    return add(paper, "g", { transform: `translate(${x} ${y})`, class: name });
  }
  function path(parent, d, attrs = {}) {
    return add(parent, "path", { d, ...attrs });
  }
  function plate(parent, r, h, top = "#fbfcf8") {
    const k = r / 2;
    path(parent, `M${-r} 0v${h}l${r} ${k}v${-h}z`, {fill: "#e5e8df"});
    path(parent, `M${r} 0v${h}l${-r} ${k}v${-h}z`, {fill: "#cfd4c9"});
    path(parent, `M${-r} 0L0 ${-k}L${r} 0L0 ${k}Z`, {fill: top});
  }
  function label(x, y, text) {
    add(paper, "text", {x, y, "text-anchor": "middle"}).textContent = text;
  }
  function bus(d) {
    path(paper, d, {stroke: "#a1a798"});
    path(paper, d, {class: "packet", pathLength: 100});
  }

  for (let i = -2; i <= 2; i++) {
    const y = 201 + 7 * i;
    bus(`M149 ${y}h107l66 -33`);
    bus(`M480 ${y - 24}l169 -84.5h46`);
    bus(`M480 ${y + 22}l169 84.5h46`);
  }
  for (let i = 0; i < 4; i++) {
    const page = group(130, 212 - i * 19, "page-stack");
    const layer = add(page, "g", {class: "floating", style: `--lift:${-i * 5}px`});
    plate(layer, 83, 7, i === 3 ? "#ffe5d4" : undefined);
    if (i === 3) {
      for (let j = 0; j < 5; j++) {
        const length = j === 4 ? 35 : 52;
        path(layer, `M${9 - j * 10} ${-29 + j * 5}l${length} ${length / 2}`, {stroke: "#c34913", "stroke-width": 2});
      }
    }
  }
  label(130, 297, "Safetensors");
  label(242, 141, "mmap");

  const memory = group(403, 180, "memory-chip");
  plate(memory, 148, 18);
  plate(add(memory, "g", {transform: "translate(0 -14)"}), 140, 10);
  const plane = add(memory, "g", {transform: "matrix(1 .5 -1 .5 0 -76)"});
  for (let i = 0; i <= 8; i++) {
    path(plane, `M0 ${i * 15.5}h124M${i * 15.5} 0v124`, {stroke: "#b1b8aa", "stroke-width": .8});
  }
  const glyphs = ["M-3 0H3M0 -3V3", "M-3 -3L3 3M-3 3L3 -3", "M-3 -3h6v6h-6z", "M-1 0h2"];
  for (let i = 0; i < 8; i++) {
    const band = add(plane, "g", {class:"band", style:`--delay:${-4.8 + i * .6}s`});
    add(band, "rect", {x: 0, y: i * 15.5, width: 124, height: 15.5});
    for (let j = 0; j < 8; j++) {
      path(band, glyphs[(i * 5 + j * 3 + i * j) % 4], {
        transform: `translate(${(j + .5) * 15.5} ${(i + .5) * 15.5})`, "stroke-width": 1.8
      });
    }
  }
  label(403, 307, "Unified Memory");
  for (const [y, name] of [[91, "CPU"], [285, "GPU"]]) {
    const chip = group(708, y, "processor");
    plate(chip, 81, 11);
    for (let i = -3; i <= 3; i++) {
      const x = 10 * i;
      path(chip, `M${x - 41} ${x / 2 + 32}l-9 4.5M${x + 41} ${-x / 2 + 32}l9 4.5`);
    }
    const die = add(chip, "g", {transform: "translate(0 -13)"});
    plate(die, 63, 12, "#252a24");
    for (let i = 0; i < 4; i++) {
      for (let j = 0; j < 4; j++) {
        const x = (i - j) * 13, v = (i + j - 3) * 6.5;
        path(die, `M${x - 11} ${v}l11 -5.5 11 5.5 -11 5.5z`, {
          class: "core-tile", style: `--delay:${-(i + j) * .32}s`
        });
      }
    }
    label(708, y + 80, name);
  }
  let visible = false;
  function sync() {
    scene.classList.toggle("live", visible && !document.hidden && !reduced.matches);
  }
  reduced.addEventListener("change", sync);
  document.addEventListener("visibilitychange", sync);
  scene.hidden = false;
  new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; sync(); }).observe(scene);
}
