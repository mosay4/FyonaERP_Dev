/* Boot: theme, login, top bar, menus/sheets, router, background badge refresh. */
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
  $("#togglePass").onclick = (e) => {
    e.preventDefault(); const i = $("#loginPass"); i.type = i.type === "password" ? "text" : "password";
    $("#togglePass i").className = `ti ti-${i.type === "password" ? "eye" : "eye-off"}`;
  };
  $("#logoutBtn").onclick = (e) => { e.preventDefault(); closeMenus(); logout(); };
  $("#userBtn").onclick = (e) => { e.preventDefault(); $("#userMenu").classList.contains("show") ? closeMenus() : openMenu("userMenu"); };
  $("#bellBtn").onclick = (e) => Bell.toggle(e);
  $("#navToggle").onclick = () => openSheet("moreSheet");
  $("#searchToggle").onclick = () => {
    const on = document.body.classList.toggle("fy-searching");
    if (on) setTimeout(() => $("#topSearchInput").focus(), 30);
  };
  $("#topSearch").onsubmit = (e) => {
    e.preventDefault(); const q = $("#topSearchInput").value.trim();
    if (!q) return;
    document.body.classList.remove("fy-searching"); $("#topSearchInput").blur(); go("customers", { q });
  };
  $("#scrim").onclick = () => { closeMenus(); closeSheets(); };
  // Swipe a sheet down to close it.
  $$(".fy-sheet").forEach((sh) => {
    let y0 = null;
    sh.addEventListener("touchstart", (e) => { y0 = sh.querySelector(".fy-sheet-panel").scrollTop <= 0 ? e.touches[0].clientY : null; }, { passive: true });
    sh.addEventListener("touchend", (e) => { if (y0 !== null && e.changedTouches[0].clientY - y0 > 70) closeSheets(); y0 = null; }, { passive: true });
  });
  document.addEventListener("click", (e) => {
    if (isPhone()) return; // phones close through the scrim
    if (!e.target.closest(".fy-pop-wrap")) closeMenus();
  });
  document.addEventListener("keydown", (e) => {
    if (e.key !== "Escape" || $("#modalHost").children.length) return;
    closeMenus(); closeSheets(); document.body.classList.remove("fy-searching");
  });
  const user = await checkSession();
  if (user) { showApp(user); startApp(); } else showLogin();
});
