/* FYONA admin — core: API, formatting, UI kit, router, layout, sign-in. */
"use strict";
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const esc = (v) => String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const TZ = "Asia/Aden";
const Pages = {};
const App = { route: "", args: {}, charts: [] };

/* ── API ── */
async function api(path, opts = {}) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), opts.timeout || 60000);
  let res;
  try {
    const init = { method: opts.method || "GET", signal: ctrl.signal, credentials: "same-origin", headers: {} };
    if (opts.form) init.body = opts.form;
    else if (opts.body !== undefined) { init.headers["Content-Type"] = "application/json"; init.body = JSON.stringify(opts.body); }
    res = await fetch("./api/" + path.replace(/^\/+/, ""), init);
  } catch (e) {
    clearTimeout(timer);
    throw new Error(e && e.name === "AbortError" ? "انتهت المهلة — الخادم لا يرد، حاول مجدداً" : "تعذر الاتصال بالخادم");
  }
  clearTimeout(timer);
  if (res.status === 401) { showLogin(); throw new Error("انتهت الجلسة — سجّل الدخول"); }
  if (opts.raw) return res;
  let data = null;
  const text = await res.text();
  try { data = text ? JSON.parse(text) : null; } catch (_) { data = { message: text }; }
  if (!res.ok) {
    let msg = (data && (data.detail || data.message)) || `خطأ ${res.status}`;
    if (typeof msg === "object") msg = msg.message || msg.code || JSON.stringify(msg);
    if (Array.isArray(data?.detail)) msg = data.detail.map((d) => d.msg || d).join("، ");
    throw new Error(msg);
  }
  return data || {};
}
const D = (r) => (r && r.data !== undefined ? r.data : r);
/** Uploaded files (/uploads/...) are fetched through the signed-in panel. */
function fileUrl(u) {
  if (!u) return "";
  if (/^(https?:|data:|blob:)/i.test(u)) return u;
  return "./api/__file__?u=" + encodeURIComponent(u.startsWith("/") ? u : "/" + u);
}

/* ── Formatting (Yemen time, 12-hour) ── */
function toDate(v) { if (!v) return null; const d = v instanceof Date ? v : new Date(v); return isNaN(d) ? null : d; }
function fmtDate(v) { const d = toDate(v); return d ? d.toLocaleDateString("ar-EG-u-nu-latn", { timeZone: TZ, year: "numeric", month: "short", day: "numeric" }) : "—"; }
function fmtTime(v) { const d = toDate(v); return d ? d.toLocaleTimeString("ar-EG-u-nu-latn", { timeZone: TZ, hour: "numeric", minute: "2-digit", second: "2-digit", hour12: true }) : "—"; }
function fmtDT(v) { const d = toDate(v); return d ? `${fmtDate(d)} · ${fmtTime(d)}` : "—"; }
function fmtAgo(v) {
  const d = toDate(v); if (!d) return "—";
  const s = Math.round((Date.now() - d.getTime()) / 1000);
  if (s < 0) { const f = -s; return f < 60 ? `بعد ${f} ث` : f < 3600 ? `بعد ${Math.round(f / 60)} د` : `بعد ${Math.round(f / 3600)} س`; }
  if (s < 45) return "الآن"; if (s < 3600) return `قبل ${Math.round(s / 60)} د`;
  if (s < 86400) return `قبل ${Math.round(s / 3600)} س`; return `قبل ${Math.round(s / 86400)} يوم`;
}
function fmtNum(n, d = 0) { const x = Number(n || 0); return x.toLocaleString("en-US", { maximumFractionDigits: d, minimumFractionDigits: 0 }); }
function fmtMoney(n, cur) { return `${fmtNum(n, 2)} ${esc(cur || "")}`.trim(); }
const PLAN_AR = { personal: "الشخصي", business: "الأعمال", premium: "الأعمال + الشخصي", free: "مجاني", trial: "تجريبي" };
const planAr = (p) => PLAN_AR[String(p || "").toLowerCase()] || p || "—";
const periodAr = (p) => ({ monthly: "شهري", yearly: "سنوي", lifetime: "مدى الحياة" }[p] || p || "—");

/* ── UI kit ── */
function icon(name, cls = "") { return `<i class="ti ti-${name} ${cls}"></i>`; }
function toast(msg, isErr = false) {
  const el = document.createElement("div");
  el.className = `fy-toast ${isErr ? "err" : "ok"}`;
  el.innerHTML = `<span class="fy-toast-ic">${icon(isErr ? "alert-triangle" : "circle-check")}</span><div class="fy-toast-msg">${esc(msg)}</div><button type="button" class="btn-close" aria-label="إغلاق"></button>`;
  $("#toasts").appendChild(el);
  const kill = () => { el.classList.add("out"); setTimeout(() => el.remove(), 220); };
  el.querySelector(".btn-close").onclick = kill;
  setTimeout(kill, isErr ? 6500 : 3800);
}
function loading(text = "جاري التحميل…") { return `<div class="fy-empty"><div class="spinner-border text-primary mb-2" role="status"></div><div>${esc(text)}</div></div>`; }
function empty(text, ic = "inbox") { return `<div class="fy-empty">${icon(ic)}<div>${esc(text)}</div></div>`; }
function errorBox(e) { return `<div class="alert alert-danger mb-0">${icon("alert-circle", "me-1")}${esc(e && e.message ? e.message : e)}</div>`; }
function chip(section, text) {
  const s = String(section || "").toLowerCase();
  const label = text || { personal: "شخصي", business: "أعمال", premium: "أعمال+شخصي", both: "القسمين" }[s] || s;
  return `<span class="fy-chip chip-${esc(s)}">${esc(label)}</span>`;
}
const STATUS = {
  pending: ["قيد الانتظار", "yellow"], approved: ["معتمد", "green"], rejected: ["مرفوض", "red"], cancelled: ["ملغي", "secondary"],
  deleted: ["محذوف", "secondary"], active: ["نشط", "green"], banned: ["محظور", "red"], suspended: ["موقوف", "orange"],
  inactive: ["غير نشط", "secondary"], paid: ["مدفوع", "green"], open: ["مفتوح", "blue"], closed: ["مغلق", "secondary"],
  trial: ["تجريبي", "azure"], expired: ["منتهي", "secondary"],
};
function badge(status) { const [t, c] = STATUS[status] || [status || "—", "secondary"]; return `<span class="badge bg-${c}-lt">${esc(t)}</span>`; }
function kpi(label, value, ic, color = "primary", sub = "") {
  return `<div class="card fy-kpi"><div class="card-body d-flex align-items-center gap-3">
    <span class="kpi-icon bg-${color}-lt text-${color}">${icon(ic)}</span>
    <div class="flex-fill"><div class="kpi-label">${esc(label)}</div><div class="kpi-value">${value}</div>${sub ? `<div class="small fy-muted">${sub}</div>` : ""}</div>
  </div></div>`;
}
function card(title, body, actions = "", cls = "") {
  return `<div class="card ${cls}">${title ? `<div class="card-header"><h3 class="card-title fy-section-title"><span class="dot"></span>${title}</h3>${actions ? `<div class="card-actions">${actions}</div>` : ""}</div>` : ""}<div class="card-body">${body}</div></div>`;
}
function tabs(id, items, active) {
  return `<ul class="nav nav-tabs mb-3" id="${id}">${items.map(([k, label, ic]) => `<li class="nav-item"><a href="#" class="nav-link ${k === active ? "active" : ""}" data-tab="${k}">${ic ? icon(ic, "me-1") : ""}${label}</a></li>`).join("")}</ul>`;
}
function onTabs(id, cb) { $$(`#${id} [data-tab]`).forEach((a) => (a.onclick = (e) => { e.preventDefault(); $$(`#${id} .nav-link`).forEach((x) => x.classList.remove("active")); a.classList.add("active"); cb(a.dataset.tab); })); }
function sw(id, on, label, hint = "") {
  return `<label class="form-check form-switch form-switch-lg mb-2"><input class="form-check-input" type="checkbox" id="${id}" ${on ? "checked" : ""}><span class="form-check-label fw-bold">${label}</span>${hint ? `<span class="form-check-description">${hint}</span>` : ""}</label>`;
}

/* Modal: a bottom sheet on phones (above the bars, its own scroll, the
   buttons always reachable), a centered dialog on desktop. */
function modal({ title = "", body = "", footer = "", size = "", onClose = null } = {}) {
  closeMenus();
  const host = document.createElement("div");
  host.className = "fy-modal-host";
  host.innerHTML = `<div class="fy-modal-backdrop"></div><div class="fy-modal" role="dialog" aria-modal="true"><div class="modal-dialog ${size ? "modal-" + size : ""}"><div class="modal-content">
    <div class="fy-grab"></div>
    ${title ? `<div class="modal-header"><h5 class="modal-title">${title}</h5><button type="button" class="btn-close" data-close aria-label="إغلاق"></button></div>` : ""}
    <div class="modal-body">${body}</div>${footer ? `<div class="modal-footer">${footer}</div>` : ""}</div></div></div>`;
  $("#modalHost").appendChild(host);
  document.body.classList.add("fy-locked");
  labelTables(host);
  let closed = false;
  const close = () => {
    if (closed) return; closed = true; document.removeEventListener("keydown", onKey);
    App.modals = (App.modals || []).filter((f) => f !== close);
    host.classList.add("closing");
    setTimeout(() => { host.remove(); if (!$("#modalHost").children.length) document.body.classList.remove("fy-locked"); }, 180);
    if (onClose) onClose();
  };
  host.querySelectorAll("[data-close]").forEach((b) => (b.onclick = close));
  host.querySelector(".fy-modal").addEventListener("mousedown", (e) => { if (e.target.classList.contains("fy-modal")) close(); });
  function onKey(e) { if (e.key === "Escape" && host === $("#modalHost").lastElementChild) close(); }
  document.addEventListener("keydown", onKey);
  (App.modals = App.modals || []).push(close);
  return { el: host, close, $: (s) => host.querySelector(s) };
}
function confirmBox(title, text, { danger = false, ok = "تأكيد" } = {}) {
  return new Promise((resolve) => {
    let done = false; const fin = (v) => { if (!done) { done = true; resolve(v); } };
    const m = modal({ title, size: "sm", onClose: () => fin(false), body: `<div class="text-secondary">${text}</div>`,
      footer: `<button class="btn" data-close>إلغاء</button><button class="btn ${danger ? "btn-danger" : "btn-primary"}" id="cbOk">${ok}</button>` });
    m.$("#cbOk").onclick = () => { fin(true); m.close(); };
  });
}
function promptBox(title, label, value = "", type = "text") {
  return new Promise((resolve) => {
    let done = false; const fin = (v) => { if (!done) { done = true; resolve(v); } };
    const m = modal({ title, size: "sm", onClose: () => fin(null), body: `<label class="form-label">${label}</label><input class="form-control" id="pbIn" type="${type}" value="${esc(value)}">`,
      footer: `<button class="btn" data-close>إلغاء</button><button class="btn btn-primary" id="pbOk">حفظ</button>` });
    const go = () => { fin(m.$("#pbIn").value); m.close(); };
    m.$("#pbOk").onclick = go;
    m.$("#pbIn").onkeydown = (e) => { if (e.key === "Enter") go(); };
    setTimeout(() => m.$("#pbIn").focus(), 50);
  });
}
async function withBtn(btn, fn) {
  if (!btn) return fn();
  const html = btn.innerHTML; btn.disabled = true; btn.innerHTML = `<span class="spinner-border spinner-border-sm me-1"></span>${btn.textContent}`;
  try { return await fn(); } finally { btn.disabled = false; btn.innerHTML = html; }
}
function chart(el, options) {
  if (!el || !window.ApexCharts) return null;
  const dark = document.body.getAttribute("data-bs-theme") === "dark";
  const base = {
    chart: { fontFamily: "Cairo, sans-serif", toolbar: { show: false }, animations: { enabled: true, speed: 400 }, background: "transparent", parentHeightOffset: 0 },
    theme: { mode: dark ? "dark" : "light" }, dataLabels: { enabled: false }, grid: { strokeDashArray: 4, borderColor: dark ? "#2a2f3a" : "#eef0f3" },
    legend: { position: "top", horizontalAlign: "right" }, colors: ["#A01530", "#1E6FD9", "#C9A227", "#2fb344", "#7c3aed", "#f76707"],
  };
  const c = new ApexCharts(el, Object.assign(base, options, { chart: Object.assign(base.chart, options.chart || {}) }));
  c.render(); App.charts.push(c); return c;
}

/* ── Navigation ── */
const NAV = [
  { key: "overview", label: "نظرة عامة", icon: "layout-dashboard" },
  { group: "العملاء" },
  { key: "customers", label: "العملاء", icon: "users" },
  { group: "الاشتراكات" },
  { key: "subscriptions", label: "طلبات الاشتراك", icon: "receipt", badge: "subs" },
  { key: "reports", label: "تقارير الاشتراكات", icon: "chart-bar" },
  { key: "plans", label: "الباقات والعروض", icon: "packages" },
  { group: "التسويق والتواصل" },
  { key: "banners", label: "اللافتات الإعلانية", icon: "photo-star" },
  { key: "notifications", label: "الإشعارات", icon: "speakerphone" },
  { key: "support", label: "الاقتراحات والدعم", icon: "messages", badge: "support" },
  { group: "التشغيل" },
  { key: "maintenance", label: "الصيانة", icon: "tool" },
  { key: "updates", label: "إدارة التحديثات", icon: "cloud-download" },
  { group: "الإدارة" },
  { key: "accounting", label: "المحاسبة الإدارية", icon: "building-bank" },
  { key: "fx", label: "أسعار الصرف", icon: "currency-dollar" },
  { key: "staff", label: "الموظفون والصلاحيات", icon: "user-shield" },
  { key: "notify_emails", label: "إيميلات الإشعارات", icon: "mail" },
];
const TABBAR = ["overview", "customers", "subscriptions", "support"];
const navBadges = {};
function navBadge(n) {
  const v = n.badge && navBadges[n.badge];
  return v ? `<span class="fy-navbadge">${v > 99 ? "99+" : v}</span>` : "";
}
function buildMobileNav() {
  const tb = $("#tabbar"); if (!tb) return;
  const inTabs = TABBAR.includes(App.route);
  tb.innerHTML = TABBAR.map((k) => NAV.find((n) => n.key === k)).map((n) => `<a href="#/${n.key}" class="${App.route === n.key ? "active" : ""}">
      <span class="fy-tab-ic">${icon(n.icon)}${navBadge(n)}</span><span>${esc(n.key === "subscriptions" ? "الاشتراكات" : n.key === "support" ? "الدعم" : n.label)}</span></a>`).join("")
    + `<a href="#" data-more class="${inTabs ? "" : "active"}"><span class="fy-tab-ic">${icon("dots-circle-horizontal")}</span><span>المزيد</span></a>`;
  tb.querySelector("[data-more]").onclick = (e) => { e.preventDefault(); openSheet("moreSheet"); };
  let html = "", open = false;
  NAV.forEach((n) => {
    if (n.group) { if (open) html += "</div>"; html += `<div class="fy-more-group">${esc(n.group)}</div><div class="fy-more-grid">`; open = true; return; }
    if (!open) { html += `<div class="fy-more-grid">`; open = true; }
    html += `<a href="#/${n.key}" class="fy-more-item ${App.route === n.key ? "active" : ""}"><span class="fy-more-ic">${icon(n.icon)}${navBadge(n)}</span><span>${esc(n.label)}</span></a>`;
  });
  if (open) html += "</div>";
  $("#moreGrid").innerHTML = html;
  $$("#moreGrid a").forEach((a) => a.addEventListener("click", () => closeSheets()));
}
function buildNav() {
  $("#nav").innerHTML = NAV.map((n) => n.group
    ? `<li class="fy-group">${esc(n.group)}</li>`
    : `<li class="nav-item"><a class="nav-link ${App.route === n.key ? "active" : ""}" href="#/${n.key}">
        <span class="nav-link-icon">${icon(n.icon)}</span><span class="nav-link-title">${esc(n.label)}</span>${navBadge(n)}</a></li>`).join("");
  buildMobileNav();
}
function setBadge(key, n) { navBadges[key] = n; buildNav(); }
function go(route, args) {
  const q = args ? "?" + new URLSearchParams(args).toString() : "";
  if (location.hash === `#/${route}${q}`) render(); else location.hash = `#/${route}${q}`;
}
function parseHash() {
  const h = location.hash.replace(/^#\/?/, "");
  const [path, qs] = h.split("?");
  const parts = path.split("/").filter(Boolean);
  return { route: parts[0] || "overview", sub: parts.slice(1), args: Object.fromEntries(new URLSearchParams(qs || "")) };
}
async function render() {
  const { route, sub, args } = parseHash();
  App.charts.forEach((c) => { try { c.destroy(); } catch (_) {} }); App.charts = [];
  App.route = route; App.args = args; App.sub = sub;
  const page = Pages[route] || Pages.overview;
  const meta = NAV.find((n) => n.key === route) || {};
  $("#pageTitle").textContent = page.title || meta.label || "";
  $("#pagePre").textContent = page.pre || "";
  $("#pageActions").innerHTML = "";
  buildNav();
  // A new page never opens under a dialog left from the previous one.
  [...(App.modals || [])].forEach((close) => close());
  closeSheets(); closeMenus();
  const c = $("#content");
  c.innerHTML = loading();
  try { await page.render(c, args, sub); } catch (e) { c.innerHTML = errorBox(e); }
  labelTables(c);
  window.scrollTo(0, 0);
}
function setActions(html) { $("#pageActions").innerHTML = html; }

/* ── Session ── */
async function checkSession() {
  try {
    const r = await fetch("./session", { credentials: "same-origin" });
    if (r.ok) { const d = await r.json(); return d.user || "admin"; }
  } catch (_) {}
  return null;
}
function showLogin() { $("#app").classList.add("d-none"); $("#login").classList.remove("d-none"); setTimeout(() => $("#loginUser").focus(), 50); }
function showApp(user) {
  $("#login").classList.add("d-none"); $("#app").classList.remove("d-none");
  $("#whoName").textContent = user; $(".fy-who").textContent = user;
  $$(".fy-avatar").forEach((a) => (a.textContent = (user || "A").charAt(0).toUpperCase()));
}
async function doLogin(e) {
  e.preventDefault();
  const btn = $("#loginBtn"); $("#loginErr").textContent = "";
  await withBtn(btn, async () => {
    try {
      const r = await fetch("./session", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ username: $("#loginUser").value.trim(), password: $("#loginPass").value }) });
      const d = await r.json().catch(() => ({}));
      if (!r.ok) { $("#loginErr").textContent = d.detail || "تعذر تسجيل الدخول"; return; }
      $("#loginPass").value = "";
      showApp(d.user); startApp();
    } catch (_) { $("#loginErr").textContent = "تعذر الاتصال بالخادم"; }
  });
}
async function logout() {
  if (!(await confirmBox("تسجيل الخروج", "سيُطلب منك اسم المستخدم وكلمة المرور في المرة القادمة.", { ok: "خروج" }))) return;
  await fetch("./session", { method: "DELETE", credentials: "same-origin" }).catch(() => {});
  location.hash = ""; showLogin();
}
function applyTheme(t) {
  document.body.setAttribute("data-bs-theme", t);
  localStorage.setItem("fy-admin-theme", t);
  const i = $("#themeBtn i"); if (i) i.className = `ti ti-${t === "dark" ? "sun" : "moon"}`;
  const m = document.querySelector('meta[name="theme-color"]'); if (m) m.content = t === "dark" ? "#120507" : "#2a0a12";
}

/* ── Sheets & menus (mobile: bottom sheets; desktop: popovers) ── */
const isPhone = () => window.matchMedia("(max-width: 1023px)").matches;
function openSheet(id) {
  closeMenus();
  const el = document.getElementById(id); if (!el) return;
  el.classList.add("open"); el.setAttribute("aria-hidden", "false");
  $("#scrim").classList.add("show"); document.body.classList.add("fy-locked");
}
function closeSheets() {
  $$(".fy-sheet.open").forEach((el) => { el.classList.remove("open"); el.setAttribute("aria-hidden", "true"); });
  if (!$$(".fy-pop.show").length) $("#scrim")?.classList.remove("show");
  if (!$("#modalHost")?.children.length) document.body.classList.remove("fy-locked");
}
function openMenu(id) {
  closeSheets();
  $$(".fy-pop.show").forEach((p) => { if (p.id !== id) p.classList.remove("show"); });
  const el = document.getElementById(id); el.classList.add("show");
  if (isPhone()) { $("#scrim").classList.add("show"); document.body.classList.add("fy-locked", "fy-menu-open"); }
}
function closeMenus() {
  if (typeof Bell !== "undefined") Bell.open = false;
  $$(".fy-pop.show").forEach((p) => p.classList.remove("show"));
  document.body.classList.toggle("fy-menu-open", false);
  if (!$$(".fy-sheet.open").length) {
    $("#scrim")?.classList.remove("show");
    if (!$("#modalHost")?.children.length) document.body.classList.remove("fy-locked");
  }
}

/* Tables become cards on phones: each cell carries its column name. */
function labelTables(root = document) {
  $$("table.table", root).forEach((t) => {
    const heads = $$("thead th", t).map((th) => th.textContent.trim());
    if (!heads.length) return;
    t.classList.add("fy-stack");
    $$("tbody tr", t).forEach((tr) => $$(":scope > td", tr).forEach((td, i) => { if (!td.hasAttribute("data-label")) td.setAttribute("data-label", heads[i] || ""); }));
  });
}
new MutationObserver((list) => {
  for (const m of list) m.addedNodes.forEach((n) => { if (n.nodeType === 1 && (n.matches?.("table, tr") || n.querySelector?.("table"))) labelTables(n.closest?.("table")?.parentElement || n); });
}).observe(document.documentElement, { childList: true, subtree: true });
