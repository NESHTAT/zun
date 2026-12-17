{
  const scene = document.getElementById("kv-cache");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  const context = 12;
  const windowSize = 4;
  const tracks = [["full", context], ["local", windowSize]].map(([name, capacity]) => {
    const row = document.getElementById(`${name}-slots`);
    const cells = Array.from({ length: capacity }, () => row.appendChild(document.createElement("span")));
    return { cells, counter: document.getElementById(`${name}-count`) };
  });
  let visible = false, timer, token = 0;
  function draw(t) {
    token = t;
    document.getElementById("kv-time").textContent = String(t).padStart(2, "0");
    for (const { cells, counter } of tracks) {
      const size = cells.length;
      counter.textContent = `${Math.min(t, size)} / ${size}`;
      cells.forEach((cell, index) => {
        const latest = t - ((t - 1 - index + size) % size);
        cell.textContent = latest > 0 ? latest : "";
        cell.classList.toggle("writing", latest === t);
      });
    }
  }
  function sync() {
    clearInterval(timer);
    if (reduced.matches) draw(7);
    else if (visible && !document.hidden) timer = setInterval(() => draw(token % context + 1), 1100);
  }
  draw(1);
  reduced.addEventListener("change", sync);
  document.addEventListener("visibilitychange", sync);
  scene.hidden = false;
  new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; sync(); }).observe(scene);
}
