/* Boot: theme, login, top bar, router, background badge refresh. */
"use strict";
let appStarted = false;
let badgeTimer = null;

function startApp() {
  if (!appStarted) {
    appStarted = true;
    window.addEventListener("hashchange", render);
    badgeTimer = setInterval(() => { if (!document.hidden) loadFeed().catch(() => {}); }, 60000);
  }
  render();
  loadFeed().catch(() => {});
}

document.addEventListener("DOMContentLoaded", async () => {
  applyTheme(localStorage.getItem("fy-admin-theme") || "light");
  $("#themeBtn").onclick = (e) => { e.preventDefault(); applyTheme(document.body.getAttribute("data-bs-theme") === "dark" ? "light" : "dark"); render(); };
  $("#loginForm").onsubmit = doLogin;
  $("#togglePass").onclick = (e) => { e.preventDefault(); const i = $("#loginPass"); i.type = i.type === "password" ? "text" : "password"; };
  $("#logoutBtn").onclick = (e) => { e.preventDefault(); $("#userMenu").classList.remove("show"); logout(); };
  $("#userBtn").onclick = (e) => { e.preventDefault(); $("#userMenu").classList.toggle("show"); };
  $("#bellBtn").onclick = (e) => Bell.toggle(e);
  $("#navToggle").onclick = () => $("#sidebar-menu").classList.toggle("show");
  $("#topSearch").onsubmit = (e) => { e.preventDefault(); const q = $("#topSearchInput").value.trim(); if (q) go("customers", { q }); };
  document.addEventListener("click", (e) => {
    if (!e.target.closest("#bellWrap") && Bell.open) { Bell.open = false; $("#bellMenu").classList.remove("show"); }
    if (!e.target.closest("#userBtn") && !e.target.closest("#userMenu")) $("#userMenu").classList.remove("show");
  });
  document.addEventListener("keydown", (e) => {
    if (e.key !== "Escape" || $("#modalHost").children.length) return;
    Bell.open = false; $("#bellMenu").classList.remove("show"); $("#userMenu").classList.remove("show");
  });
  const user = await checkSession();
  if (user) { showApp(user); startApp(); } else showLogin();
});
