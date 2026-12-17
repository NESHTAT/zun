const choice = new URLSearchParams(location.search).get("lang");
const ru = choice === "ru" || (choice !== "en" && navigator.language.startsWith("ru"));
document.documentElement.lang = ru ? "ru" : "en";
if (ru) document.title = "ZUN — проверка моделей на Apple Silicon";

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
