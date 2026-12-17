{
  const byId = id => document.getElementById(id);
  const surface = byId("surface");
  const cards = document.querySelectorAll(".cards svg");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  const radius = 94, height = 145, a = .98;
  const axes = [[1, 0, 0], [0, 1, 0], [0, 0, 1]];
  const labels = byId("axis-labels").children;
  const directions = Array.from({ length: 48 }, (_, i) => {
    const angle = i * Math.PI / 24;
    return [Math.cos(angle), Math.sin(angle)];
  });
  const visible = new Set();
  let playing = !reduced.matches;
  let elapsed = 0, last = null, frame = 0;
  let drag = null;

  // Rotate the model basis in screen space, retaining any manual orientation.
  function rotate(i, j, angle) {
    const c = Math.cos(angle), s = Math.sin(angle);
    for (const axis of axes) {
      const u = axis[i], v = axis[j];
      axis[i] = c * u - s * v;
      axis[j] = s * u + c * v;
    }
  }
  rotate(1, 2, 1.24);
  rotate(0, 1, .42);

  function draw() {
    const [X, Y, Z] = axes;
    const z = height * .88 * Math.sin(elapsed * Math.PI / 7);
    let guides = "";
    axes.forEach(([x, y], i) => {
      const length = Math.hypot(x, y);
      const scale = 229 / Math.max(.85, length);
      guides += `M${-x * 216},${-y * 216}L${x * 216},${y * 216}`;
      labels[i].setAttribute("x", x * scale);
      labels[i].setAttribute("y", y * scale + 6);
      labels[i].setAttribute("opacity", Math.max(0, Math.min(1, (length - .72) * 9)));
    });
    byId("axes").setAttribute("d", guides);
    const paths = ["", "", ""];
    // Two families of straight lines: x + iy = exp(it) (1 ± iαz).
    // The highlighted point is where one ruling meets the moving section.
    for (let i = 0; i < directions.length; i++) {
      const [cos, sin] = directions[i];
      const x = radius * (cos * X[0] + sin * Y[0]);
      const y = radius * (cos * X[1] + sin * Y[1]);
      const depth = radius * (cos * X[2] + sin * Y[2]);
      for (const sign of [-1, 1]) {
        const dx = Z[0] + sign * a * (cos * Y[0] - sin * X[0]);
        const dy = Z[1] + sign * a * (cos * Y[1] - sin * X[1]);
        const dz = Z[2] + sign * a * (cos * Y[2] - sin * X[2]);
        const point = h => `${(x + h * dx).toFixed(2)},${(y + h * dy).toFixed(2)}`;
        const line = (start, end) => `M${point(start)}L${point(end)}`;
        if (i === 12) {
          paths[2] += line(-height, height);
        } else if (Math.abs(depth) < Math.abs(dz * height)) {
          const crossing = -depth / dz;
          paths[Number(dz < 0)] += line(-height, crossing);
          paths[Number(dz > 0)] += line(crossing, height);
        } else {
          paths[Number(depth >= 0)] += line(-height, height);
        }
        if (i === 12 && sign === 1) {
          byId("probe").setAttribute("cx", x + z * dx);
          byId("probe").setAttribute("cy", y + z * dy);
        }
      }
    }
    ["back", "front", "rulings"].forEach((id, i) => byId(id).setAttribute("d", paths[i]));
    // Each circular section projects to an ellipse perpendicular to the z axis.
    const angle = Math.atan2(Z[0], -Z[1]) * 180 / Math.PI;
    function ring(id, h) {
      const ellipse = byId(id);
      const r = Math.hypot(radius, a * h);
      ellipse.setAttribute("transform", `translate(${h * Z[0]} ${h * Z[1]}) rotate(${angle})`);
      ellipse.setAttribute("rx", r);
      ellipse.setAttribute("ry", Math.max(.01, r * Math.abs(Z[2])));
    }
    ring("upper", height);
    ring("lower", -height);
    ring("slice", z);
  }

  function tick(now) {
    if (last === null) last = now;
    if (now - last >= 1000 / 30 - .5) {
      const dt = Math.min(now - last, 100) / 1000;
      elapsed += dt;
      rotate(2, 0, dt * .34 * Math.cos(elapsed * .21));
      rotate(1, 2, dt * .29 * Math.sin(elapsed * .28 - .65));
      rotate(0, 1, dt * .18);
      last = now;
      draw();
    }
    frame = requestAnimationFrame(tick);
  }

  function sync() {
    const active = playing && !document.hidden;
    for (const card of cards) {
      card.classList.toggle("running", !reduced.matches && !document.hidden && visible.has(card));
    }
    if (active && visible.has(surface) && !drag) {
      if (!frame) frame = requestAnimationFrame(tick);
    } else {
      cancelAnimationFrame(frame);
      frame = 0;
      last = null;
    }
    const russian = document.documentElement.lang === "ru";
    const action = playing ? (russian ? "Остановить вращение" : "Pause rotation")
      : (russian ? "Запустить вращение" : "Start rotation");
    byId("surface-title").textContent = action + (russian ? ". Перетащите для вращения" : ". Drag to rotate");
    surface.setAttribute("aria-label", byId("surface-title").textContent);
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
  surface.addEventListener("pointerdown", event => {
    if (!event.isPrimary || event.button !== 0) return;
    surface.setPointerCapture(event.pointerId);
    drag = { id: event.pointerId, x: event.clientX, y: event.clientY, moved: false };
    sync();
  });
  surface.addEventListener("pointermove", event => {
    if (drag?.id !== event.pointerId) return;
    const dx = event.clientX - drag.x, dy = event.clientY - drag.y;
    if (!drag.moved && Math.hypot(dx, dy) < 4) return;
    drag.moved = true;
    drag.x = event.clientX;
    drag.y = event.clientY;
    const speed = 5 / surface.clientWidth;
    rotate(2, 0, dx * speed);
    rotate(2, 1, dy * speed);
    draw();
  });
  surface.addEventListener("lostpointercapture", event => {
    if (drag?.id !== event.pointerId) return;
    drag = null;
    sync();
  });
  surface.addEventListener("pointerup", event => {
    if (drag?.id !== event.pointerId) return;
    if (!drag.moved) playing = !playing;
    drag = null;
    sync();
  });
  surface.addEventListener("keydown", event => {
    if (event.key !== " " && event.key !== "Enter") return;
    event.preventDefault();
    if (!event.repeat) playing = !playing;
    sync();
  });
  draw();
  sync();
}
