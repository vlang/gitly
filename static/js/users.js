const showUserEls = [...document.querySelectorAll(".data-show-user")];

showUserEls.forEach(showUserEl => {
  showUserEl.addEventListener("click", () => {
    const panelEl = document.getElementById(showUserEl.getAttribute("aria-controls"));
    const expanded = panelEl.hidden;
    panelEl.hidden = !expanded;
    showUserEl.setAttribute("aria-expanded", String(expanded));
    showUserEl.textContent = expanded ? "Hide user" : "Show user";
  });
});
