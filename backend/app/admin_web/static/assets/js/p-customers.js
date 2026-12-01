/* Customers: search (FYONA ID / phone / email / name), customer page with
   subscription, devices, actions and the per-customer verification center. */
"use strict";
const SEARCH_MODES = [["auto", "تلقائي", "wand"], ["code", "رقم فيونا", "id-badge-2"], ["phone", "الجوال", "phone"], ["email", "البريد", "mail"], ["name", "الاسم", "user"]];
let custMode = "auto";
let otpTimer = null;
function stopOtpTimer() { if (otpTimer) { clearInterval(otpTimer); otpTimer = null; } }
window.addEventListener("hashchange", stopOtpTimer);

const PROVIDER = { google: ["Google", "brand-google"], apple: ["Apple", "brand-apple"], email: ["البريد", "mail"], phone: ["الجوال", "phone"], firebase: ["Firebase", "flame"], internal: ["داخلي", "lock"] };
function providerBadge(p) { const [t, ic] = PROVIDER[(p || "email").toLowerCase()] || [p, "user"]; return `<span class="badge bg-secondary-lt">${icon(ic)} ${esc(t)}</span>`; }

Pages.customers = {
  title: "العملاء", pre: "البحث والملفات ومركز التحقق",
  async render(c, args, sub) {
    if (sub && sub[0]) return renderCustomer(c, sub[0], args.tab || "profile");
    const q = args.q || "";
    if (args.by) custMode = args.by;
    c.innerHTML = `
      <div class="card mb-3"><div class="card-body">
        <form id="custForm" class="row g-2 align-items-center">
          <div class="col-lg-6"><div class="input-icon"><span class="input-icon-addon">${icon("search")}</span>
            <input class="form-control form-control-lg" id="custQ" value="${esc(q)}" placeholder="رقم فيونا (6 خانات)، رقم الجوال، البريد الإلكتروني أو الاسم"></div></div>
          <div class="col-lg-auto"><div class="btn-group w-100" id="custModes">${SEARCH_MODES.map(([k, l, ic]) => `<button type="button" class="btn ${k === custMode ? "btn-primary" : ""}" data-m="${k}">${icon(ic, "me-1")}${l}</button>`).join("")}</div></div>
          <div class="col-lg-auto"><button class="btn btn-primary btn-lg w-100">${icon("search", "me-1")}بحث</button></div>
        </form>
        <div class="small fy-muted mt-2">${icon("info-circle")} يدعم البحث عملاء Google و Apple عبر البريد المسجل، وأرقام الجوال بأي صيغة (مع أو بدون رمز الدولة).</div>
      </div></div>
      <div class="card"><div id="custRes">${loading()}</div></div>`;
    $$("#custModes [data-m]").forEach((b) => (b.onclick = () => { custMode = b.dataset.m; $$("#custModes .btn").forEach((x) => x.classList.toggle("btn-primary", x === b)); }));
    $("#custForm").onsubmit = (e) => { e.preventDefault(); go("customers", { q: $("#custQ").value.trim(), by: custMode }); };
    await loadCustomers(q, custMode, 1);
  },
};

async function loadCustomers(q, by, page) {
  const box = $("#custRes");
  try {
    const d = D(await api(`admin/customers/search?q=${encodeURIComponent(q)}&by=${by}&page=${page}&per_page=25`));
    const rows = d.customers || [];
    if (!rows.length) { box.innerHTML = empty(q ? "لا يوجد عميل مطابق" : "لا يوجد عملاء بعد", "user-search"); return; }
    if (q && rows.length === 1 && page === 1) { location.hash = `#/customers/${rows[0].id}`; return; }
    const pages = Math.max(1, Math.ceil(d.total / d.per_page));
    box.innerHTML = `<div class="card-header"><h3 class="card-title">${q ? `نتائج «${esc(q)}»` : "أحدث العملاء"} <span class="badge bg-primary-lt ms-1">${fmtNum(d.total)}</span></h3></div>
      <div class="table-responsive"><table class="table table-vcenter card-table table-hover">
        <thead><tr><th>العميل</th><th>رقم فيونا</th><th>الجوال</th><th>طريقة الدخول</th><th>القسم</th><th>الاشتراك</th><th>التسجيل</th><th></th></tr></thead>
        <tbody>${rows.map((u) => `<tr class="fy-click" data-id="${u.id}">
          <td><div class="d-flex align-items-center gap-2"><span class="avatar avatar-sm bg-primary-lt">${esc((u.full_name || "؟").charAt(0))}</span>
            <div><div class="fw-bold">${esc(u.full_name || "—")}</div><div class="small fy-muted ltr">${esc(u.email || "")}</div></div></div></td>
          <td><span class="badge bg-dark-lt mono">${esc(u.fyona_id || "—")}</span></td>
          <td class="ltr">${esc(u.phone || "—")}</td><td>${providerBadge(u.auth_provider)}</td>
          <td>${u.usage_mode ? chip(u.usage_mode) : "—"}</td>
          <td>${(u.packages || []).map((p) => chip(p)).join(" ") || `<span class="fy-muted">—</span>`}</td>
          <td class="small">${fmtDate(u.created_at)}</td><td>${badge(u.status)}</td></tr>`).join("")}</tbody></table></div>
      ${pages > 1 ? `<div class="card-footer d-flex justify-content-between align-items-center"><span class="fy-muted">صفحة ${page} من ${pages}</span>
        <div class="btn-group"><button class="btn" ${page <= 1 ? "disabled" : ""} id="pgPrev">السابق</button><button class="btn" ${page >= pages ? "disabled" : ""} id="pgNext">التالي</button></div></div>` : ""}`;
    $$("#custRes tr[data-id]").forEach((tr) => (tr.onclick = () => (location.hash = `#/customers/${tr.dataset.id}`)));
    if ($("#pgPrev")) $("#pgPrev").onclick = () => loadCustomers(q, by, page - 1);
    if ($("#pgNext")) $("#pgNext").onclick = () => loadCustomers(q, by, page + 1);
  } catch (e) { box.innerHTML = `<div class="card-body">${errorBox(e)}</div>`; }
}

async function renderCustomer(c, id, tab) {
  const u = D(await api(`admin/customers/${id}`));
  $("#pageTitle").textContent = u.full_name || "عميل";
  $("#pagePre").innerHTML = `<a href="#/customers">العملاء</a> / ملف العميل`;
  setActions(`<a href="#/customers" class="btn">${icon("arrow-right", "me-1")}رجوع</a>`);
  c.innerHTML = `
    <div class="card mb-3"><div class="card-body d-flex flex-wrap align-items-center gap-3">
      <span class="avatar avatar-xl bg-primary text-white fs-1">${esc((u.full_name || "؟").charAt(0))}</span>
      <div class="flex-fill">
        <div class="h2 mb-1">${esc(u.full_name || "—")} ${badge(u.status)}</div>
        <div class="d-flex flex-wrap gap-3 fy-muted">
          <span>${icon("id-badge-2")} رقم فيونا: <b class="mono text-body">${esc(u.fyona_id || "—")}</b></span>
          <span class="ltr">${icon("phone")} ${esc(u.phone || "—")}</span>
          <span class="ltr">${icon("mail")} ${esc(u.email || "—")}</span>
          <span>${providerBadge(u.auth_provider)}</span>
        </div>
      </div>
      <div class="text-center px-3">${u.live_otp ? `<a href="#/customers/${id}?tab=otp" class="btn btn-success">${icon("shield-check", "me-1")}${u.live_otp} كود ساري الآن</a>` : `<span class="fy-muted small">لا يوجد كود تحقق ساري</span>`}</div>
    </div></div>
    ${tabs("custTabs", [["profile", "الملف", "user"], ["sub", "الاشتراك", "receipt"], ["devices", `الأجهزة (${(u.devices || []).length})`, "devices"], ["otp", "مركز التحقق", "shield-check"], ["actions", "إجراءات", "settings"]], tab)}
    <div id="custPanel"></div>`;
  const show = (t) => { stopOtpTimer(); history.replaceState(null, "", `#/customers/${id}?tab=${t}`); custPanel(u, t); };
  onTabs("custTabs", show);
  custPanel(u, tab);
}

function custPanel(u, t) {
  const p = $("#custPanel");
  if (t === "profile") {
    const row = (k, v) => `<div class="col-md-4"><div class="fy-muted small">${k}</div><div class="fw-bold">${v}</div></div>`;
    p.innerHTML = card("بيانات العميل", `<div class="row g-3">
      ${row("الاسم", esc(u.full_name || "—"))}${row("رقم فيونا", `<span class="mono">${esc(u.fyona_id || "—")}</span>`)}
      ${row("الجوال", `<span class="ltr">${esc(u.phone || "—")}</span> ${u.phone_verified_at ? `<span class="badge bg-green-lt">موثّق</span>` : ""}`)}
      ${row("البريد", `<span class="ltr">${esc(u.email || "—")}</span> ${u.email_verified ? `<span class="badge bg-green-lt">موثّق</span>` : ""}`)}
      ${row("طريقة الدخول", providerBadge(u.auth_provider))}${row("القسم المفضل", u.usage_mode ? chip(u.usage_mode) : "—")}
      ${row("المنشأة", esc(u.organization?.name || "—"))}${row("عدد الفروع", fmtNum(u.branches))}${row("اللغة", esc(u.language || "—"))}
      ${row("تاريخ التسجيل", fmtDT(u.created_at))}${row("آخر دخول", fmtDT(u.last_login_at))}</div>
      <div class="alert alert-secondary mt-3 mb-0 small">${icon("lock")} بيانات العميل المالية (الشخصي والأعمال) محفوظة على أجهزته فقط ولا تُخزَّن على السيرفر.</div>`);
  } else if (t === "sub") {
    const subs = u.subscriptions || {};
    const keys = Object.keys(subs);
    p.innerHTML = `<div class="row row-cards">${keys.length ? keys.map((k) => {
        const s = subs[k] || {}; const end = toDate(s.end_date); const left = end ? Math.ceil((end - Date.now()) / 86400000) : null;
        return `<div class="col-md-4"><div class="card"><div class="card-body">
          <div class="d-flex justify-content-between mb-2">${chip(k, planAr(k))}${badge(s.status)}</div>
          <div class="small fy-muted">من ${fmtDate(s.start_date)} إلى ${fmtDate(s.end_date)}</div>
          <div class="h2 mt-2 mb-0 ${left !== null && left < 0 ? "text-danger" : ""}">${left === null ? "—" : left < 0 ? "منتهي" : `${left} يوم متبقٍ`}</div></div></div></div>`;
      }).join("") : `<div class="col-12">${card("", empty("لا يوجد اشتراك", "receipt-off"))}</div>`}</div>
      <div class="mt-3">${card("إجراء على الاشتراك", u.organization ? `<div class="row g-2 align-items-end">
        <div class="col-md-3"><label class="form-label">الإجراء</label><select class="form-select" id="saAct">
          <option value="extend">تمديد (إضافة أيام)</option><option value="activate">تفعيل / إعادة تفعيل</option>
          <option value="cancel">إلغاء / إيقاف</option><option value="change_plan">تغيير الباقة</option></select></div>
        <div class="col-md-3"><label class="form-label">الباقة</label><select class="form-select" id="saPlan">
          <option value="personal">الشخصي</option><option value="business">الأعمال</option><option value="premium">الأعمال + الشخصي</option></select></div>
        <div class="col-md-2"><label class="form-label">الأيام</label><input class="form-control" id="saDays" type="number" min="1" value="30"></div>
        <div class="col-md-2"><button class="btn btn-primary w-100" id="saGo">تنفيذ</button></div></div>` : empty("لا توجد منشأة مرتبطة بهذا العميل"))}</div>`;
    if ($("#saGo")) $("#saGo").onclick = (e) => withBtn(e.currentTarget, async () => {
      const action = $("#saAct").value; const body = { action, plan_name: $("#saPlan").value };
      if (action === "extend" || action === "activate") body.days = parseInt($("#saDays").value, 10) || 30;
      try { await api(`admin/orgs/${u.organization.id}/subscription`, { method: "PUT", body }); toast("تم تحديث الاشتراك"); render(); } catch (err) { toast(err.message, true); }
    });
  } else if (t === "devices") {
    const ds = u.devices || [];
    p.innerHTML = card("أجهزة العميل", ds.length ? `<div class="table-responsive"><table class="table table-vcenter mb-0"><thead><tr><th>الجهاز</th><th>النظام</th><th>إصدار التطبيق</th><th>الحالة</th><th>آخر نشاط</th></tr></thead><tbody>
      ${ds.map((d) => `<tr><td><b>${esc(d.name || d.model || "جهاز")}</b> ${d.is_primary ? `<span class="badge bg-primary-lt">الرئيسي</span>` : ""}</td>
        <td>${esc(d.os || "—")} ${esc(d.os_version || "")}</td><td class="mono">${esc(d.app_version || "—")}</td>
        <td>${d.revoked ? `<span class="badge bg-secondary-lt">ملغي</span>` : d.trusted ? `<span class="badge bg-green-lt">موثوق</span>` : `<span class="badge bg-yellow-lt">بانتظار الموافقة</span>`}</td>
        <td class="small">${fmtDT(d.last_seen)}</td></tr>`).join("")}</tbody></table></div>` : empty("لا توجد أجهزة", "device-mobile-off"));
  } else if (t === "otp") {
    p.innerHTML = `<div class="alert alert-info">${icon("info-circle", "me-1")}
      إذا طلب العميل كود التحقق ولم يصله عبر واتساب أو الرسائل النصية، يظهر طلبه هنا بتاريخه ووقته. اضغط «إظهار الكود» وأعطه الكود ليُدخله في التطبيق خلال صلاحيته (5 دقائق). كل إظهار يُسجَّل.</div>
      <div class="card"><div class="card-header"><h3 class="card-title">طلبات الكود</h3><div class="card-actions"><span class="small fy-muted" id="otpTick">تحديث تلقائي كل 10 ثوانٍ</span></div></div><div id="otpList">${loading()}</div></div>`;
    const load = async () => {
      try {
        const d = D(await api(`admin/customers/${u.id}/otp`));
        $("#otpList") && ($("#otpList").innerHTML = otpTable(d.requests || [], false));
        bindReveal();
      } catch (e) { $("#otpList") && ($("#otpList").innerHTML = `<div class="card-body">${errorBox(e)}</div>`); }
    };
    load(); otpTimer = setInterval(load, 10000);
  } else if (t === "actions") {
    p.innerHTML = card("إجراءات الحساب", `<div class="d-flex flex-wrap gap-2">
      ${u.email_verified ? "" : `<button class="btn btn-success" id="acVerify">${icon("circle-check", "me-1")}اعتماد الحساب (دخول دون كود البريد)</button>`}
      <button class="btn ${u.status === "banned" ? "btn-success" : "btn-danger"}" id="acBan">${icon(u.status === "banned" ? "lock-open" : "ban", "me-1")}${u.status === "banned" ? "رفع الحظر" : "حظر العميل"}</button></div>`);
    if ($("#acVerify")) $("#acVerify").onclick = async () => { try { await api(`admin/users/${u.id}`, { method: "PUT", body: { email_verified: true } }); toast("تم اعتماد الحساب"); render(); } catch (e) { toast(e.message, true); } };
    $("#acBan").onclick = async () => {
      const ban = u.status !== "banned";
      if (ban && !(await confirmBox("حظر العميل", "لن يتمكن العميل من الدخول حتى يُرفع الحظر.", { danger: true, ok: "حظر" }))) return;
      try { await api(`admin/users/${u.id}`, { method: "PUT", body: { status: ban ? "banned" : "active" } }); toast(ban ? "تم الحظر" : "تم رفع الحظر"); render(); } catch (e) { toast(e.message, true); }
    };
  }
}

const DELIVERY = { delivered: ["وصل", "green", "checks"], read: ["قُرئ", "green", "checks"], verified: ["تم التحقق", "green", "circle-check"], failed: ["لم يصل", "red", "alert-triangle"],
  queued: ["بالانتظار", "secondary", "clock"], sent: ["أُرسل", "blue", "send"], fallback_sms: ["تحويل للرسائل", "orange", "message"], expired: ["انتهى", "secondary", "clock-off"], locked: ["مقفل", "red", "lock"] };
function deliveryBadge(r) { const [t, c, ic] = DELIVERY[r.delivery] || DELIVERY[r.status] || [r.delivery || r.status, "secondary", "point"]; return `<span class="badge bg-${c}-lt">${icon(ic)} ${esc(t)}</span>`; }
function channelLabel(r) { return ({ whatsapp: `${icon("brand-whatsapp")} واتساب`, sms: `${icon("message")} SMS`, device: `${icon("device-mobile")} جهاز موثوق` }[r.channel] || esc(r.channel)) + (r.sms_sent ? ` <span class="small fy-muted">+ SMS</span>` : ""); }

function otpTable(rows, withCustomer) {
  if (!rows.length) return `<div class="card-body">${empty("لا توجد طلبات كود", "shield")}</div>`;
  return `<div class="table-responsive"><table class="table table-vcenter card-table mb-0"><thead><tr>
    ${withCustomer ? "<th>العميل</th>" : ""}<th>التاريخ</th><th>الوقت</th><th>الغرض</th><th>القناة</th><th>التوصيل</th><th>المحاولات</th><th>الصلاحية</th><th></th></tr></thead><tbody>
    ${rows.map((r) => `<tr class="${r.live ? "otp-live" : ""}">
      ${withCustomer ? `<td>${r.customer ? `<a href="#/customers/${r.user_id}?tab=otp"><b>${esc(r.customer.name)}</b></a><div class="small mono fy-muted">${esc(r.customer.fyona_id || "")}</div>` : `<span class="fy-muted">تسجيل جديد</span>`}<div class="small ltr fy-muted">${esc(r.phone || "")}</div></td>` : ""}
      <td>${fmtDate(r.created_at)}</td><td class="fw-bold">${fmtTime(r.created_at)}</td>
      <td>${esc(r.purpose_ar)}</td><td>${channelLabel(r)}</td><td>${deliveryBadge(r)}${r.whatsapp_error ? `<div class="small text-danger mono">${esc(r.whatsapp_error)}</div>` : ""}</td>
      <td>${r.attempts}/${r.max_attempts}</td>
      <td class="small">${r.live ? `<span class="text-success fw-bold">ساري · ينتهي ${fmtAgo(r.expires_at)}</span>` : r.verified_at ? `تحقق ${fmtTime(r.verified_at)}` : `<span class="fy-muted">منتهي</span>`}</td>
      <td>${r.live ? `<button class="btn btn-sm btn-primary" data-reveal="${r.id}">${icon("eye", "me-1")}إظهار الكود</button>` : ""}</td></tr>`).join("")}</tbody></table></div>`;
}

function bindReveal() {
  $$("[data-reveal]").forEach((b) => (b.onclick = () => withBtn(b, async () => {
    try {
      const d = D(await api(`admin/otp/${b.dataset.reveal}/reveal`, { method: "POST" }));
      let left = d.seconds_left;
      const m = modal({ title: `كود التحقق — ${esc(d.purpose_ar)}`, size: "sm", body: `<div class="text-center">
        <div class="otp-code my-2" id="otpBig">${esc(d.code)}</div>
        <div class="fy-muted">ينتهي خلال <b id="otpLeft">${left}</b> ثانية · المحاولات المتبقية ${d.attempts_left}</div>
        <div class="small fy-muted mt-2">${icon("shield-lock")} أعطِ الكود للعميل بنفسه فقط بعد التأكد من هويته.</div></div>`,
        footer: `<button class="btn" id="otpCopy">${icon("copy", "me-1")}نسخ</button><button class="btn btn-primary" data-close>تم</button>` });
      m.$("#otpCopy").onclick = () => { navigator.clipboard?.writeText(d.code); toast("تم النسخ"); };
      const t = setInterval(() => { left -= 1; const el = m.$("#otpLeft"); if (!el || left < 0) { clearInterval(t); if (el) { m.$("#otpBig").classList.add("text-secondary"); el.textContent = "0"; } return; } el.textContent = left; }, 1000);
    } catch (e) { toast(e.message, true); }
  })));
}

/* Global verification center: every code request, newest first. */
let otpFilter = "all";
Pages.otp = {
  title: "مركز التحقق", pre: "طلبات أكواد OTP لكل العملاء",
  async render(c) {
    c.innerHTML = `<div class="alert alert-info">${icon("lifebuoy", "me-1")}
      عند تعطل مزود واتساب أو الرسائل النصية تظهر الطلبات هنا مباشرة بتاريخها ووقتها (بتوقيت اليمن، 12 ساعة). اضغط «إظهار الكود» لتعطيه للعميل ويدخل بشكل سليم.</div>
      <div class="card"><div class="card-header">${tabs("otpTabs", [["all", "الكل", "list"], ["failed", "لم تصل", "alert-triangle"], ["live", "السارية الآن", "clock-play"]], otpFilter).replace("mb-3", "card-header-tabs")}
        <div class="card-actions"><span class="small fy-muted">تحديث تلقائي</span></div></div><div id="otpAll">${loading()}</div></div>`;
    onTabs("otpTabs", (t) => { otpFilter = t; load(); });
    const load = async () => {
      try {
        const d = D(await api(`admin/otp/recent?only=${otpFilter}&limit=120`));
        if (!$("#otpAll")) return;
        $("#otpAll").innerHTML = otpTable(d.requests || [], true); bindReveal();
      } catch (e) { $("#otpAll") && ($("#otpAll").innerHTML = `<div class="card-body">${errorBox(e)}</div>`); }
    };
    await load(); stopOtpTimer(); otpTimer = setInterval(load, 10000);
  },
};
