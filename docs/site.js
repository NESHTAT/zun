const choice = new URLSearchParams(location.search).get("lang");
const ru = choice === "ru" || (choice !== "en" && navigator.language.startsWith("ru"));
document.documentElement.lang = ru ? "ru" : "en";
if (ru) document.title = "ZUN — локальные модели на Apple Silicon";

const menu = document.querySelector("#menu");
const nav = document.querySelector("#navigation");
menu.setAttribute("aria-label", ru ? "Меню" : "Menu");
function setMenu(open) {
  menu.setAttribute("aria-expanded", String(open));
  nav.classList.toggle("open", open);
}
menu.addEventListener("click", () => setMenu(!nav.classList.contains("open")));
document.addEventListener("click", event => {
  if (!menu.contains(event.target)) setMenu(false);
});
document.addEventListener("keydown", event => {
  if (event.key === "Escape" && nav.classList.contains("open")) {
    setMenu(false);
    menu.focus();
  }
});

const slider = document.querySelector("#available");
const result = document.querySelector("#result");
const unit = ru ? "ГиБ" : "GiB";
const format = new Intl.NumberFormat(ru ? "ru" : "en", {minimumFractionDigits: 2, maximumFractionDigits: 2});
// `zun plan` for Inkling 2 Mini ZUN Q4, 4096 tokens, including 3 GiB reserve.
const budget = 18753582068;
function update() {
  const gib = slider.valueAsNumber;
  const bytes = gib * 2 ** 30;
  const delta = bytes - budget;
  const amount = `${format.format(Math.abs(delta) / 2 ** 30)} ${unit}`;
  document.querySelector("#amount").value = gib;
  document.querySelector("#bytes").textContent = bytes;
  slider.setAttribute("aria-valuetext", `${gib} ${unit}`);
  result.classList.toggle("short", delta < 0);
  result.textContent = delta < 0
    ? (ru ? `Не хватает ${amount}` : `Short by ${amount}`)
    : (ru ? `Останется ${amount}` : `${amount} remaining`);
}
slider.disabled = false;
slider.addEventListener("input", update);
update();

for (const button of document.querySelectorAll("[data-copy]")) {
  if (!navigator.clipboard) continue;
  button.hidden = false;
  const label = button.innerText;
  button.addEventListener("click", async () => {
    const code = document.getElementById(button.dataset.copy);
    try {
      await navigator.clipboard.writeText(code.textContent);
      button.textContent = ru ? "Скопировано" : "Copied";
    } catch {
      window.getSelection().selectAllChildren(code);
      button.textContent = ru ? "Нажмите ⌘C" : "Press ⌘C";
    }
    setTimeout(() => { button.textContent = label; }, 1800);
  });
}
