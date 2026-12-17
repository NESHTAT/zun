{
  const byId = id => document.getElementById(id);
  const alpha = byId("alpha"), rotate = byId("rotate"), motion = byId("motion");
  const surface = byId("surface");
  const cards = document.querySelectorAll(".cards svg");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  const radius = 94, height = 145, tilt = .32;
  const vertical = Math.sqrt(1 - tilt ** 2);
  const visible = new Set();
  let playing = !reduced.matches;
  let elapsed = 0, last = null, frame = 0;

  function draw() {
    const a = alpha.valueAsNumber;
    const phase = elapsed * Math.PI / 14;
    const z = height * .88 * Math.sin(phase * 2);
    const paths = ["", "", ""];
    // Two families of straight lines: x + iy = exp(it) (1 ± iαz).
    // The highlighted point is where one ruling meets the moving section.
    for (let i = 0; i < 48; i++) {
      const t = i * Math.PI / 24 + phase;
      const cos = Math.cos(t), sin = Math.sin(t);
      const layer = i === 12 ? 2 : Number(sin >= 0);
      for (const sign of [-1, 1]) {
        const x = 320 + radius * cos, y = 245 + radius * sin * tilt;
        const dx = -sign * a * sin, dy = sign * a * cos * tilt - vertical;
        const point = h => `${(x + h * dx).toFixed(2)},${(y + h * dy).toFixed(2)}`;
        paths[layer] += `M${point(-height)}L${point(height)}`;
        if (layer === 2 && sign === 1) {
          byId("probe").setAttribute("cx", x + z * dx);
          byId("probe").setAttribute("cy", y + z * dy);
        }
      }
    }
    ["back", "front", "rulings"].forEach((id, i) => byId(id).setAttribute("d", paths[i]));
    const r = Math.hypot(radius, a * z);
    ring("slice", z, r);
    byId("depth").textContent = (z / radius).toFixed(2).replace("-", "−");
    byId("radius").textContent = (r / radius).toFixed(2);
    surface.style.setProperty("--sway", `${4 * (Math.cos(phase) - 1)}deg`);
  }

  function ring(id, z, r) {
    const ellipse = byId(id);
    ellipse.setAttribute("cx", 320);
    ellipse.setAttribute("cy", 245 - z * vertical);
    ellipse.setAttribute("rx", r);
    ellipse.setAttribute("ry", r * tilt);
  }

  function resize() {
    const a = alpha.valueAsNumber;
    byId("coefficient").value = a.toFixed(2);
    const r = Math.hypot(radius, a * height);
    ring("upper", height, r);
    ring("lower", -height, r);
    draw();
  }

  function tick(now) {
    if (last === null) last = now;
    if (now - last >= 1000 / 30 - .5) {
      elapsed += Math.min(now - last, 100) / 1000;
      last = now;
      draw();
    }
    frame = requestAnimationFrame(tick);
  }

  function sync() {
    const active = playing && !document.hidden;
    for (const card of cards) card.classList.toggle("running", active && visible.has(card));
    if (active && visible.has(surface)) {
      if (!frame) frame = requestAnimationFrame(tick);
    } else {
      cancelAnimationFrame(frame);
      frame = 0;
      last = null;
    }
    const russian = document.documentElement.lang === "ru";
    motion.textContent = playing ? (russian ? "Пауза" : "Pause") : (russian ? "Пуск" : "Play");
    motion.title = playing ? (russian ? "Приостановить анимации" : "Pause animations")
      : (russian ? "Запустить анимации" : "Play animations");
    motion.setAttribute("aria-label", motion.title);
  }

  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      if (entry.isIntersecting) visible.add(entry.target);
      else visible.delete(entry.target);
    }
    sync();
  });
  for (const graphic of [surface, ...cards]) observer.observe(graphic);
  document.addEventListener("visibilitychange", sync);
  reduced.addEventListener("change", () => { playing = !reduced.matches; sync(); });
  motion.addEventListener("click", () => { playing = !playing; sync(); });
  alpha.addEventListener("input", resize);
  rotate.addEventListener("click", () => {
    const turned = rotate.getAttribute("aria-pressed") !== "true";
    rotate.setAttribute("aria-pressed", String(turned));
    surface.classList.toggle("turned", turned);
  });
  resize();
  sync();
}
