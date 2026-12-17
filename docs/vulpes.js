{
  const scene = document.querySelector(".scene");
  const tails = document.querySelector("#tails");
  const toggle = document.querySelector("#unfold");
  const sample = document.querySelector("#sample");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  const svg = (tag, attrs) => {
    const node = document.createElementNS(tails.namespaceURI, tag);
    for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, value);
    return node;
  };

  // Two cubic segments per filament in both states, so SVG can interpolate
  // each control point directly. The four outer fans mirror around x = 380.
  function plume(index, u) {
    const w = 44 * Math.sin(u * Math.PI / 2);
    const curl = 16 * (1 - u * u);
    const forms = [
      [333,516, 221,499+w, 212,597+w, 114,540+w*.74, 73,515+w*.65, 92+curl,486+w*.4, 33,457],
      [331,487, 193,487+w, 193,407+w, 118,390+w, 43,373+w, 68+curl,313+w*.42, 13,276],
      [339,462, 248+w,391-w, 208+w,332-w, 169+w,259-w*.6, 130+w,186-w*.2, 58+curl+w*.4,214, 65,121],
      [354,444, 320+w,347, 244+w,292, 249+w,209, 254+w,126, 181+curl+w*.4,113, 208,46],
      [379,419, 379+w,325, 413+w,250, 373+w,179, 333+w,108, 424+w*.55,99+curl, 386,14],
    ];
    const points = forms[Math.min(index, 8 - index)];
    if (index > 4) {
      for (let i = 0; i < points.length; i += 2) points[i] = 760 - points[i];
    }
    return points;
  }
  function stream(index, u) {
    const y = 131 + 52 * index;
    const mid = 310 + (y - 310) * .55 + u * 10;
    return [26,310, 97,310 + u * 25, 115,mid + (310 - y) * .22, 151,mid,
      187,mid + (y - 310) * .22, 198,y + u * 7, 259,y];
  }
  function path(points) {
    return `M${points.slice(0, 2).join(" ")}C${points.slice(2).join(" ")}`;
  }
  const fans = [];
  for (let i = 0; i < 9; i++) {
    let tail = "", lines = "";
    for (let j = -11; j <= 11; j++) {
      tail += path(plume(i, j / 11));
      lines += path(stream(i, j / 11));
    }
    const group = svg("g", {class: "fan"});
    group.style.setProperty("--delay", `${Math.abs(i - 4) * 85}ms`);
    const threads = svg("path", {d: tail, "stroke-width": 1.15, "stroke-opacity": .59});
    const highlight = svg("path", {d: path(plume(i, .09)), "stroke-width": 2.4,
      pathLength: 100, class: "spark"});
    group.append(threads, highlight);
    tails.append(group);
    fans.push({threads, tail, lines});
  }

  function morph(node, to, delay) {
    const from = node.getAttribute("d");
    node.setAttribute("d", to);
    if (reduced.matches) return;
    const motion = svg("animate", {
      attributeName: "d", values: `${from};${from};${to}`,
      keyTimes: `0;${delay};1`, dur: ".95s", begin: "indefinite",
      calcMode: "spline", keySplines: "0 0 1 1; .64 0 .18 1",
    });
    node.append(motion);
    motion.addEventListener("endEvent", () => motion.remove(), {once: true});
    motion.beginElement();
  }
  toggle.hidden = false;
  toggle.addEventListener("click", () => {
    if (toggle.getAttribute("aria-disabled") === "true") return;
    const open = sample.hidden;
    sample.hidden = !open;
    scene.classList.toggle("expanded", open);
    toggle.setAttribute("aria-expanded", String(open));
    toggle.querySelector("[lang=en]").textContent = open ? "Back to the fox" : "Reveal metrics";
    toggle.querySelector("[lang=ru]").textContent = open ? "Вернуть лиса" : "Показать метрики";
    fans.forEach(({threads, tail, lines}, i) => morph(threads, open ? lines : tail, .01 + i * .023));
    if (!reduced.matches) {
      toggle.setAttribute("aria-disabled", "true");
      setTimeout(() => toggle.removeAttribute("aria-disabled"), 960);
    }
  });

  // Run entrance effects once, only when content actually enters the viewport.
  if ("IntersectionObserver" in window && !reduced.matches) {
    const observer = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        entry.target.classList.add("entered");
        observer.unobserve(entry.target);
      }
    });
    document.querySelectorAll("section > h2, .trace, .planner, .terminal, .summary, .metrics")
      .forEach(node => observer.observe(node));
  }
}
