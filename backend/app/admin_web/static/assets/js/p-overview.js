/* Overview: both sections at a glance + growth/revenue analytics. */
"use strict";
let ovPeriod = localStorage.getItem("fy-ov-period") || "30d";
let ovRevCur = localStorage.getItem("fy-rev-cur") || "USD";
const OV_PERIODS = [["7d", "7 أيام"], ["30d", "30 يوماً"], ["90d", "90 يوماً"], ["12m", "12 شهراً"]];
const REV_CURS = ["USD", "SAR", "YER", "YER_NEW", "AED", "EUR", "EGP", "KWD", "QAR", "OMR", "BHD", "JOD", "TRY", "GBP"];

Pages.overview = {
  title: "نظرة عامة", pre: "القسم الشخصي وقسم الأعمال",
  async render(c) {
    setActions(`<div class="btn-group">${OV_PERIODS.map(([k, l]) => `<button class="btn ${k === ovPeriod ? "btn-primary" : ""}" data-p="${k}">${l}</button>`).join("")}</div>`);
    $$("#pageActions [data-p]").forEach((b) => (b.onclick = () => { ovPeriod = b.dataset.p; localStorage.setItem("fy-ov-period", ovPeriod); render(); }));
    const [cen, an, pend] = await Promise.all([
      api("admin/center/overview").then(D),
      api(`admin/analytics/overview?period=${ovPeriod}`).then(D).catch(() => null),
      api("admin/subscription-requests?status=pending").then(D).catch(() => []),
    ]);
    const pending = (pend.requests || pend || []);
    setBadge("subs", pending.length);
    const u = cen.users, s = cen.subscriptions, m = cen.maintenance;
    const maintOn = m.app || m.personal || m.business || m.stopped_personal || m.stopped_business;
    c.innerHTML = `
      ${maintOn ? `<div class="alert alert-danger d-flex align-items-center gap-2">${icon("tool")}<div class="flex-fill"><b>الصيانة مفعّلة:</b>
        ${m.app ? "التطبيق بالكامل · " : ""}${m.personal ? "القسم الشخصي · " : ""}${m.business ? "قسم الأعمال · " : ""}
        ${m.stopped_personal ? `${m.stopped_personal} زر/ميزة في الشخصي · ` : ""}${m.stopped_business ? `${m.stopped_business} زر/ميزة في الأعمال` : ""}</div>
        <a href="#/maintenance" class="btn btn-sm btn-danger">إدارة الصيانة</a></div>` : ""}
      <div class="row row-cards">
        <div class="col-sm-6 col-xl-3">${kpi("إجمالي العملاء", fmtNum(u.total), "users", "primary", `+${fmtNum(u.new_24h)} اليوم · +${fmtNum(u.new_7d)} هذا الأسبوع`)}</div>
        <div class="col-sm-6 col-xl-3">${kpi("طلبات تنتظر الاعتماد", fmtNum(pending.length), "receipt", "yellow", `<a href="#/subscriptions">فتح الطلبات</a>`)}</div>
        <div class="col-sm-6 col-xl-3">${kpi("أجهزة نشطة اليوم", fmtNum(cen.devices.active_24h), "device-mobile", "green", Object.entries(cen.devices.by_os || {}).map(([k, v]) => `${esc(k)} ${fmtNum(v)}`).join(" · ") || "—")}</div>
        <div class="col-sm-6 col-xl-3">${kpi("أكواد التحقق (24 ساعة)", fmtNum(cen.otp_24h.total), "shield-check", cen.otp_24h.failed ? "red" : "azure", `${fmtNum(cen.otp_24h.verified)} تم · <span class="${cen.otp_24h.failed ? "text-danger fw-bold" : ""}">${fmtNum(cen.otp_24h.failed)} فشل</span>`)}</div>
      </div>
      <div class="row row-cards mt-1">
        <div class="col-lg-6">${sectionCard("personal", "القسم الشخصي", "user", [
          ["مستخدمو الشخصي", fmtNum(u.personal)], ["اشتراك الشخصي النشط", fmtNum(s.personal)],
          ["اشتراك أعمال+شخصي", fmtNum(s.premium)], ["لافتات معروضة", fmtNum(cen.banners.personal + cen.banners.both)],
        ], m.personal)}</div>
        <div class="col-lg-6">${sectionCard("business", "قسم الأعمال", "building-store", [
          ["مستخدمو الأعمال", fmtNum(u.business)], ["اشتراك الأعمال النشط", fmtNum(s.business)],
          ["الفروع", fmtNum(cen.branches)], ["لافتات معروضة", fmtNum(cen.banners.business + cen.banners.both)],
        ], m.business)}</div>
      </div>
      <div class="row row-cards mt-1">
        <div class="col-lg-8">${card("نمو العملاء", `<div id="chUsers" style="min-height:280px"></div>`)}</div>
        <div class="col-lg-4">${card("مزيج الاشتراكات النشطة", `<div id="chMix" style="min-height:280px"></div>`)}</div>
      </div>
      <div class="row row-cards mt-1">
        <div class="col-lg-7">${card("الإيرادات", `<div id="chRev" style="min-height:260px"></div>`)}</div>
        <div class="col-lg-5">${card("إيراد الفترة بعملة واحدة", `<div id="revBox">${loading()}</div>`,
          `<select class="form-select form-select-sm" id="revCur">${REV_CURS.map((x) => `<option ${x === ovRevCur ? "selected" : ""}>${x}</option>`).join("")}</select>`)}</div>
      </div>
      <div class="row row-cards mt-1">
        <div class="col-lg-6">${card("أحدث طلبات الاشتراك", `<div id="ovReqs"></div>`, `<a href="#/subscriptions" class="btn btn-sm">الكل</a>`)}</div>
        <div class="col-lg-6">${card("إصدارات التطبيق على الأجهزة", (cen.devices.top_versions || []).length
          ? `<table class="table table-sm table-vcenter mb-0"><tbody>${cen.devices.top_versions.map((v) => `<tr><td class="ltr">${esc(v.label)}</td><td class="text-end fw-bold">${fmtNum(v.count)}</td></tr>`).join("")}</tbody></table>`
          : empty("لا توجد أجهزة مسجلة", "device-mobile"))}</div>
      </div>`;
    $("#ovReqs").innerHTML = pending.length ? `<div class="list-group list-group-flush">${pending.slice(0, 6).map((r) => `
      <a href="#/subscriptions?open=${r.id}" class="list-group-item list-group-item-action d-flex align-items-center gap-2">
        <span class="avatar avatar-sm bg-primary-lt">${esc((r.user_name || "؟").charAt(0))}</span>
        <div class="flex-fill"><div class="fw-bold">${esc(r.user_name || "—")}</div><div class="small fy-muted">${esc(planAr(r.plan_name))} · ${fmtAgo(r.created_at)}</div></div>${badge(r.status)}</a>`).join("")}</div>`
      : empty("لا توجد طلبات تنتظر", "circle-check");
    if (an) {
      const ut = an.users_trend || [];
      chart($("#chUsers"), { chart: { type: "area", height: 280 }, stroke: { curve: "smooth", width: 2 },
        fill: { type: "gradient", gradient: { opacityFrom: .35, opacityTo: .02 } },
        series: [{ name: "عملاء جدد", data: ut.map((x) => Number(x.count) || 0) }], xaxis: { categories: ut.map((x) => x.label), tickAmount: Math.min(8, Math.max(1, ut.length - 1)), labels: { rotate: 0, hideOverlappingLabels: true, formatter: (v) => String(v || "").slice(5) } } });
      const rt = an.revenue_trend || [];
      chart($("#chRev"), { chart: { type: "bar", height: 260 }, plotOptions: { bar: { borderRadius: 6, columnWidth: "55%" } },
        series: [{ name: "الإيراد", data: rt.map((x) => Number(x.count) || 0) }], xaxis: { categories: rt.map((x) => x.label), tickAmount: Math.min(8, Math.max(1, rt.length - 1)), labels: { rotate: 0, hideOverlappingLabels: true } } });
    } else {
      $("#chUsers").innerHTML = empty("تعذر تحميل التحليلات"); $("#chRev").innerHTML = empty("تعذر تحميل التحليلات");
    }
    chart($("#chMix"), { chart: { type: "donut", height: 280 }, labels: ["الشخصي", "الأعمال", "أعمال+شخصي"],
      colors: ["#1E6FD9", "#A01530", "#C9A227"], series: [s.personal, s.business, s.premium],
      plotOptions: { pie: { donut: { size: "68%", labels: { show: true, total: { show: true, label: "الإجمالي" } } } } } });
    $("#revCur").onchange = (e) => { ovRevCur = e.target.value; localStorage.setItem("fy-rev-cur", ovRevCur); loadRev(); };
    loadRev();
  },
};

function sectionCard(sec, title, ic, rows, inMaint) {
  return `<div class="card h-100"><div class="card-header"><h3 class="card-title d-flex align-items-center gap-2">
      <span class="avatar avatar-sm ${sec === "personal" ? "bg-blue-lt" : "bg-primary-lt"}">${icon(ic)}</span>${title}</h3>
      <div class="card-actions">${inMaint ? `<span class="badge bg-red text-white">${icon("tool")} صيانة</span>` : `<span class="badge bg-green-lt">${icon("circle-check")} يعمل</span>`}</div></div>
    <div class="card-body"><div class="row g-3">${rows.map(([l, v]) => `<div class="col-6"><div class="fy-muted small">${l}</div><div class="h2 mb-0">${v}</div></div>`).join("")}</div></div></div>`;
}

async function loadRev() {
  const box = $("#revBox"); if (!box) return;
  try {
    const d = D(await api(`admin/analytics/revenue-converted?period=${ovPeriod}&currency=${ovRevCur}`));
    box.innerHTML = `<div class="display-6 fw-bold text-primary mb-2">${fmtMoney(d.total || 0, ovRevCur)}</div>
      <table class="table table-sm mb-1"><tbody>${(d.lines || []).map((x) => `<tr><td>${esc(x.currency)}</td><td>${fmtMoney(x.amount)}</td>
        <td class="text-end">${x.converted == null ? `<span class="text-warning">بلا سعر</span>` : "≈ " + fmtMoney(x.converted, ovRevCur)}</td></tr>`).join("") || `<tr><td>${empty("لا توجد إيرادات في الفترة")}</td></tr>`}</tbody></table>
      ${(d.unconverted || []).length ? `<div class="small text-warning">غير مشمولة (لا سعر صرف): ${esc(d.unconverted.map((x) => x.currency).join("، "))}</div>` : ""}`;
  } catch (e) { box.innerHTML = errorBox(e); }
}
