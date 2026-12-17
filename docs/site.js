const choice = new URLSearchParams(location.search).get("lang");
const ru = choice === "ru" || (choice !== "en" && navigator.language.startsWith("ru"));
document.documentElement.lang = ru ? "ru" : "en";
if (ru) document.title = "ZUN — проверка моделей на Apple Silicon";

function revealSection() {
  const section = document.getElementById(location.hash.slice(1));
  if (section instanceof HTMLDetailsElement) section.open = true;
}
window.addEventListener("hashchange", revealSection);
revealSection();
for (const link of document.querySelectorAll('a[href="#roadmap"], a[href="#studio"]')) {
  link.addEventListener("click", () => {
    if (location.hash === link.hash) revealSection();
  });
}

for (const group of document.querySelectorAll(".examples, .stages")) {
  group.hidden = false;
  group.addEventListener("click", event => {
    const selected = event.target.closest("button");
    if (!selected) return;
    for (const button of group.querySelectorAll("button")) {
      button.setAttribute("aria-pressed", String(button === selected));
      document.getElementById(button.getAttribute("aria-controls")).hidden = button !== selected;
    }
  });
}

document.querySelector("#qwen-results").addEventListener("click", () => {
  document.querySelector('#model [value="qwen4"]').click();
});
document.querySelector('#models a[href="#memory"]').addEventListener("click", () => {
  document.querySelector('#context [value="4"]').click();
  document.querySelector('#priority [value="quiet"]').click();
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
  document.querySelectorAll("h2, .cards article, .catalog, .pipeline, #charts, #start > .commands").forEach(node => observer.observe(node));
}

const unit = ru ? "ГиБ" : "GiB";

for (const button of document.querySelectorAll(".commands button")) {
  button.hidden = false;
  const code = button.parentElement.querySelector("code");
  if (!navigator.clipboard?.writeText) {
    button.textContent = ru ? "Выделить код" : "Select code";
    button.addEventListener("click", () => window.getSelection().selectAllChildren(code));
    continue;
  }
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
