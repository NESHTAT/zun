const choice = new URLSearchParams(location.search).get("lang");
const ru = choice === "ru" || (choice !== "en" && navigator.language.startsWith("ru"));
document.documentElement.lang = ru ? "ru" : "en";
if (ru) document.title = "ZUN — проверка моделей на Apple Silicon";

const examples = document.querySelector(".examples");
examples.hidden = false;
examples.addEventListener("click", event => {
  const selected = event.target.closest("button");
  if (!selected) return;
  for (const button of examples.querySelectorAll("button")) {
    button.setAttribute("aria-pressed", String(button === selected));
    document.getElementById(button.getAttribute("aria-controls")).hidden = button !== selected;
  }
});

// Keep content visible without JavaScript and animate each section only once.
if ("IntersectionObserver" in window && !matchMedia("(prefers-reduced-motion: reduce)").matches) {
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      entry.target.classList.add("arrived");
      observer.unobserve(entry.target);
    }
  }, { threshold: .08 });
  document.querySelectorAll("h2, .cards article, #charts, #start > .commands").forEach(node => observer.observe(node));
}

const slider = document.querySelector("#available");
const unit = ru ? "ГиБ" : "GiB";
const format = new Intl.NumberFormat(document.documentElement.lang, {minimumFractionDigits: 2, maximumFractionDigits: 2});
function calculate() {
  const gib = slider.valueAsNumber;
  const bytes = gib * 2 ** 30;
  // Inkling 2 Mini ZUN Q4, 4096 tokens, including the 3 GiB reserve.
  const delta = bytes - 18753582068;
  const amount = `${format.format(Math.abs(delta) / 2 ** 30)} ${unit}`;
  document.querySelector("#amount").value = `${gib} ${unit}`;
  document.querySelector("#bytes").textContent = bytes;
  document.querySelector("#margin").value = delta < 0
    ? (ru ? `Не хватает ${amount}` : `Short by ${amount}`)
    : (ru ? `Останется ${amount}` : `${amount} remaining`);
}
slider.addEventListener("input", calculate);
calculate();

for (const button of document.querySelectorAll(".commands button")) {
  if (!navigator.clipboard) continue;
  button.hidden = false;
  const code = button.parentElement.querySelector("code");
  button.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(code.textContent);
      button.textContent = ru ? "Скопировано" : "Copied";
    } catch {
      window.getSelection().selectAllChildren(code);
      button.textContent = ru ? "Нажмите ⌘C" : "Press ⌘C";
    }
    setTimeout(() => { button.textContent = ru ? "Скопировать" : "Copy"; }, 1800);
  });
}
