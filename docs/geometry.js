{
  const alpha = document.querySelector("#alpha");
  const mesh = document.querySelector("#mesh");
  const rotate = document.querySelector("#rotate");
  const radius = 94;
  const height = 145;
  const tilt = .32;
  const vertical = Math.sqrt(1 - tilt ** 2);

  function draw() {
    const a = alpha.valueAsNumber;
    document.querySelector("#coefficient").value = a.toFixed(2);
    // Two families of straight lines: x + iy = exp(it) (1 ± iαz).
    // Orthographic projection, with one unit equal to `radius` SVG units.
    const paths = [[], [], []];
    for (let i = 0; i < 48; i++) {
      const t = i * Math.PI / 24;
      const cos = Math.cos(t), sin = Math.sin(t);
      for (const sign of [-1, 1]) {
        function point(z) {
          const x = radius * cos - sign * a * z * sin;
          const y = radius * sin + sign * a * z * cos;
          return `${(320 + x).toFixed(2)},${(245 + y * tilt - z * vertical).toFixed(2)}`;
        }
        const layer = i === 12 ? 2 : Number(sin >= 0);
        paths[layer].push(`M${point(-height)}L${point(height)}`);
      }
    }
    function ring(z) {
      const r = Math.hypot(radius, a * z);
      return `<ellipse cx="320" cy="${245 - z * vertical}" rx="${r}" ry="${r * tilt}"/>`;
    }
    mesh.innerHTML = `
      <path d="${paths[0].join("")}" opacity=".28"/>
      <path d="${paths[1].join("")}" stroke-width="1.25"/>
      <g stroke-width="1.7">${ring(height)}${ring(-height)}</g>
      <g stroke="var(--accent)" stroke-width="2.8">
        ${ring(0)}<path d="${paths[2].join("")}"/>
        <circle cx="320" cy="${245 + radius * tilt}" r="5" fill="var(--accent)"/>
      </g>`;
  }
  alpha.addEventListener("input", draw);
  rotate.addEventListener("click", () => {
    const turned = rotate.getAttribute("aria-pressed") !== "true";
    rotate.setAttribute("aria-pressed", String(turned));
    document.querySelector("#projection").style.transform = `rotate(${turned ? -24 : 24}deg)`;
  });
  draw();
}
