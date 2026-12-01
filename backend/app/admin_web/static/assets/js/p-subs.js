/* Subscriptions: one place for manual (bank receipt) requests and automatic
   (Stripe) payments, with approve / reject / extend / cancel, plus reports. */
"use strict";
let subState = { source: "requests", status: "pending", from: "", to: "" };
const SUB_STATUS = [["pending", "قيد الانتظار", "clock"], ["approved", "معتمد", "circle-check"], ["rejected", "مرفوض", "circle-x"], ["cancelled", "ملغي", "ban"], ["all", "الكل", "list"]];

Pages.subscriptions = {
  title: "طلبات الاشتراك", pre: "يدوي بسند تحويل أو تلقائي بالبطاقة",
  async render(c, args) {
    c.innerHTML = `
      <div class="card mb-3"><div class="card-body d-flex flex-wrap gap-2 align-items-center">
        <div class="btn-group" id="subSrc">
          <button class="btn ${subState.source === "requests" ? "btn-primary" : ""}" data-s="requests">${icon("file-invoice", "me-1")}يدوي (سند تحويل)</button>
          <button class="btn ${subState.source === "stripe" ? "btn-primary" : ""}" data-s="stripe">${icon("credit-card", "me-1")}تلقائي (Stripe)</button>
        </div>
        <div class="ms-auto d-flex gap-2 align-items-center"><span class="fy-muted">من</span><input type="date" class="form-control" id="subFrom" value="${subState.from}">
          <span class="fy-muted">إلى</span><input type="date" class="form-control" id="subTo" value="${subState.to}"></div>
      </div></div>
      <div class="card"><div class="card-header" id="subHead"></div><div id="subList">${loading()}</div></div>`;
    $$("#subSrc [data-s]").forEach((b) => (b.onclick = () => { subState.source = b.dataset.s; render(); }));
    $("#subFrom").onchange = (e) => { subState.from = e.target.value; loadSubs(); };
    $("#subTo").onchange = (e) => { subState.to = e.target.value; loadSubs(); };
    await loadSubs();
    if (args.open) openRequest(args.open);
  },
};

async function loadSubs() {
  const head = $("#subHead"), box = $("#subList");
  if (subState.source === "stripe") {
    head.innerHTML = `<h3 class="card-title">${icon("credit-card", "me-1")}اشتراكات مدفوعة بالبطاقة — تُفعَّل تلقائياً</h3>`;
    try {
      const rows = D(await api("admin/subscription-invoices?status=paid&payment_method=stripe")) || [];
      window.__stripeRows = rows;
      box.innerHTML = rows.length ? `<div class="table-responsive"><table class="table table-vcenter card-table table-hover"><thead><tr><th>المنشأة / العميل</th><th>الباقة</th><th>المدة</th><th>المبلغ</th><th>البطاقة</th><th>التاريخ</th></tr></thead><tbody>
        ${rows.map((x) => `<tr class="fy-click" data-st="${x.id}"><td><b>${esc(x.organization_name || "—")}</b><div class="small fy-muted ltr">${esc(x.user_email || "")}</div></td>
          <td>${chip(x.plan_name, planAr(x.plan_name))}</td><td>${periodAr(x.period)}</td><td class="fw-bold">${fmtMoney(x.amount, x.currency)}</td>
          <td>${esc((x.card_brand || "—").toUpperCase())}</td><td class="small">${fmtDT(x.created_at)}</td></tr>`).join("")}</tbody></table></div>` : `<div class="card-body">${empty("لا توجد اشتراكات تلقائية مدفوعة", "credit-card-off")}</div>`;
      $$("[data-st]").forEach((tr) => (tr.onclick = () => openStripe(tr.dataset.st)));
    } catch (e) { box.innerHTML = `<div class="card-body">${errorBox(e)}</div>`; }
    return;
  }
  head.innerHTML = tabs("subTabs", SUB_STATUS, subState.status).replace("mb-3", "card-header-tabs");
  onTabs("subTabs", (t) => { subState.status = t; loadSubs(); });
  const q = new URLSearchParams({ status: subState.status });
  if (subState.from) q.set("from", subState.from);
  if (subState.to) q.set("to", subState.to);
  try {
    const d = D(await api(`admin/subscription-requests?${q}`));
    const rows = d.requests || d || [];
    if (subState.status === "pending") setBadge("subs", rows.length);
    box.innerHTML = rows.length ? `<div class="table-responsive"><table class="table table-vcenter card-table table-hover"><thead><tr><th>العميل</th><th>الباقة</th><th>المدة</th><th>المبلغ</th><th>تاريخ الطلب</th><th>الحالة</th></tr></thead><tbody>
      ${rows.map((x) => `<tr class="fy-click" data-rq="${x.id}"><td><div class="d-flex align-items-center gap-2"><span class="avatar avatar-sm bg-primary-lt">${esc((x.user_name || "؟").charAt(0))}</span>
        <div><b>${esc(x.user_name || "—")}</b><div class="small fy-muted ltr">${esc(x.user_email || x.user_phone || "")}</div></div></div></td>
        <td>${chip(x.plan_name, planAr(x.plan_name))}</td><td>${periodAr(x.period)}</td><td class="fw-bold">${x.amount ? fmtMoney(x.amount, x.currency) : "—"}</td>
        <td class="small">${fmtDT(x.created_at)}</td><td>${badge(x.status)}</td></tr>`).join("")}</tbody></table></div>`
      : `<div class="card-body">${empty("لا توجد طلبات بهذه الحالة", "receipt-off")}</div>`;
    $$("[data-rq]").forEach((tr) => (tr.onclick = () => openRequest(tr.dataset.rq)));
  } catch (e) { box.innerHTML = `<div class="card-body">${errorBox(e)}</div>`; }
}

async function openRequest(id) {
  try {
    const x = D(await api(`admin/subscription-requests/${id}`));
    const r = x.request || x;
    const proofs = (r.proof_images && r.proof_images.length) ? r.proof_images : (r.proof_image_url ? [r.proof_image_url] : []);
    const row = (k, v) => `<div class="col-md-6"><div class="fy-muted small">${k}</div><div class="fw-bold">${v}</div></div>`;
    const m = modal({ size: "lg", title: `طلب اشتراك ${badge(r.status)}`, body: `
      <div class="d-flex align-items-center gap-3 mb-3"><span class="avatar avatar-lg bg-primary text-white">${esc((r.user_name || "؟").charAt(0))}</span>
        <div><div class="h3 mb-0">${esc(r.user_name || "—")}</div><div class="fy-muted ltr">${esc(r.user_email || "")}</div></div>
        ${r.user_id ? `<a class="btn btn-sm ms-auto" href="#/customers/${r.user_id}" data-close>${icon("user", "me-1")}ملف العميل</a>` : ""}</div>
      <div class="row g-3 mb-3">${row("الباقة", chip(r.plan_name, planAr(r.plan_name)))}${row("المدة", periodAr(r.period))}
        ${row("المبلغ المطلوب", r.amount ? fmtMoney(r.amount, r.currency) : "—")}${row("الجوال", `<span class="ltr">${esc(r.user_phone || "—")}</span>`)}
        ${row("المنشأة", esc(r.org_name || "—"))}${row("تاريخ الطلب", fmtDT(r.created_at))}</div>
      <div class="mb-3"><div class="fy-muted small mb-1">رسالة العميل</div><div class="p-2 rounded bg-secondary-lt">${esc(r.message || "لا توجد رسالة")}</div></div>
      ${r.status === "rejected" && r.rejection_reason ? `<div class="alert alert-danger">سبب الرفض: ${esc(r.rejection_reason)}</div>` : ""}
      <div class="fy-muted small mb-2">سندات التحويل (${proofs.length})</div>
      <div class="row g-2">${proofs.length ? proofs.map((u) => /\.pdf/i.test(u)
        ? `<div class="col-4"><a class="card card-sm text-center p-3" target="_blank" href="${fileUrl(u)}">${icon("file-type-pdf", "fs-1")}<div>PDF</div></a></div>`
        : `<div class="col-4"><a target="_blank" href="${fileUrl(u)}"><img class="proof-img" loading="lazy" src="${fileUrl(u)}" alt="سند"></a></div>`).join("") : `<div class="col-12">${empty("لم يرفع العميل أي سند", "photo-off")}</div>`}</div>`,
      footer: r.status === "pending"
        ? `<button class="btn btn-outline-danger me-auto" id="rqReject">${icon("x", "me-1")}رفض مع السبب</button><button class="btn btn-primary" id="rqApprove">${icon("check", "me-1")}اعتماد وتفعيل</button>`
        : r.status === "approved"
          ? `<button class="btn btn-outline-danger me-auto" id="rqCancel">إلغاء الاشتراك</button><button class="btn" id="rqExtend">تمديد</button>`
          : `<button class="btn" data-close>إغلاق</button>` });
    const re = () => { m.close(); loadSubs(); };
    if (m.$("#rqReject")) m.$("#rqReject").onclick = async () => {
      const reason = await promptBox("رفض الطلب", "سبب الرفض (يصل للعميل كإشعار)");
      if (!reason || !reason.trim()) return;
      try { await api(`admin/subscription-requests/${id}/reject`, { method: "PUT", body: { reason: reason.trim() } }); toast("تم الرفض وأُرسل السبب للعميل"); re(); } catch (e) { toast(e.message, true); }
    };
    if (m.$("#rqApprove")) m.$("#rqApprove").onclick = () => { m.close(); approveRequest(id, r); };
    if (m.$("#rqCancel")) m.$("#rqCancel").onclick = async () => {
      if (!(await confirmBox("إلغاء الاشتراك", "إلغاء اشتراك هذا العميل؟", { danger: true, ok: "إلغاء الاشتراك" }))) return;
      try { await api(`admin/subscription-requests/${id}/cancel-subscription`, { method: "PUT" }); toast("تم إلغاء الاشتراك"); re(); } catch (e) { toast(e.message, true); }
    };
    if (m.$("#rqExtend")) m.$("#rqExtend").onclick = async () => {
      const days = await promptBox("تمديد الاشتراك", "عدد الأيام", "30", "number");
      if (!days) return;
      try { await api(`admin/subscription-requests/${id}/extend`, { method: "POST", body: { days: parseInt(days, 10) } }); toast("تم التمديد"); re(); } catch (e) { toast(e.message, true); }
    };
  } catch (e) { toast(e.message, true); }
}

async function approveRequest(id, r) {
  try {
    const [banksR, plansR] = await Promise.all([api("admin/accounting/banks"), api("admin/plans")]);
    const banks = (D(banksR).banks || D(banksR) || []);
    const plans = (D(plansR).plans || []).filter((p) => p.is_active && ["personal", "business", "premium"].includes(p.package_type));
    const wanted = (r.currency || "SAR").toUpperCase();
    const names = [...new Set(banks.map((b) => String(b.bank_name || "").trim()).filter(Boolean))];
    const cursOf = (name) => { const s = new Set(); banks.filter((b) => b.bank_name === name).forEach((b) => { if (b.currency) s.add(b.currency.toUpperCase()); (b.currencies || []).forEach((c) => s.add(String(c.currency || c).toUpperCase())); }); return [...s]; };
    const rowFor = (name, cur) => banks.find((b) => b.bank_name === name && [b.currency, ...(b.currencies || []).map((c) => c.currency || c)].map((x) => String(x || "").toUpperCase()).includes(cur));
    const m = modal({ size: "lg", title: "اعتماد الاشتراك — تأكيد بيانات الدفع", body: `
      <p class="fy-muted">راجع السند ثم حدّد الباقة النهائية والبنك المستلم والمبلغ والعملة. بعد التأكيد يُفعَّل الاشتراك فوراً ويصل للعميل إشعار وفاتورة.</p>
      <div class="mb-3"><label class="form-label">الباقة النهائية</label><select class="form-select" id="apPlan">${plans.map((p) => `<option value="${p.id}" ${p.package_type === r.plan_name ? "selected" : ""}>${esc(p.name)} — ${esc(String(p.price_yearly ?? ""))} ${esc(p.currency || "")}</option>`).join("")}</select></div>
      <div class="row g-2"><div class="col-md-7"><label class="form-label">البنك المستلم</label><select class="form-select" id="apBank">${names.map((n) => `<option>${esc(n)}</option>`).join("")}</select></div>
        <div class="col-md-5"><label class="form-label">العملة</label><select class="form-select" id="apCur"></select></div></div>
      <div class="mt-3"><label class="form-label">المبلغ المستلم فعلياً</label><input class="form-control" id="apAmount" type="number" step="0.01" value="${r.amount ? Number(r.amount) : ""}">
        <div class="form-hint">طلب العميل: ${r.amount ? fmtMoney(r.amount, wanted) : "—"}</div></div>`,
      footer: `<button class="btn" data-close>رجوع</button><button class="btn btn-primary" id="apGo">${icon("check", "me-1")}تأكيد الاعتماد والتفعيل</button>` });
    const fillCur = () => { const cs = cursOf(m.$("#apBank").value); m.$("#apCur").innerHTML = (cs.length ? cs : ["SAR"]).map((c) => `<option ${c === wanted ? "selected" : ""}>${c}</option>`).join(""); };
    const firstWithWanted = names.find((n) => cursOf(n).includes(wanted)); if (firstWithWanted) m.$("#apBank").value = firstWithWanted;
    m.$("#apBank").onchange = fillCur; fillCur();
    m.$("#apGo").onclick = (e) => withBtn(e.currentTarget, async () => {
      const amount = parseFloat(m.$("#apAmount").value); const cur = m.$("#apCur").value; const bank = rowFor(m.$("#apBank").value, cur);
      if (!bank) return toast("لا يوجد حساب بنكي بهذه العملة — أضفه من المحاسبة الإدارية", true);
      if (!(amount > 0)) return toast("أدخل المبلغ المستلم (أكبر من صفر)", true);
      try {
        await api(`admin/subscription-requests/${id}/approve`, { method: "PUT", body: { bank_account_id: bank.id, plan_id: m.$("#apPlan").value, currency: cur, amount } });
        toast("تم الاعتماد والتفعيل — أُرسل إشعار وفاتورة للعميل"); m.close(); loadSubs();
      } catch (err) { toast(err.message, true); }
    });
  } catch (e) { toast(e.message, true); }
}

function openStripe(id) {
  const x = (window.__stripeRows || []).find((v) => String(v.id) === String(id)); if (!x) return;
  const m = modal({ size: "lg", title: `${icon("credit-card", "me-1")}اشتراك تلقائي (Stripe)`, body: `
    <div class="row g-3 mb-3">
      <div class="col-md-6"><div class="fy-muted small">المنشأة</div><b>${esc(x.organization_name || "—")}</b></div><div class="col-md-6"><div class="fy-muted small">البريد</div><b class="ltr">${esc(x.user_email || "—")}</b></div>
      <div class="col-md-4"><div class="fy-muted small">الباقة</div>${chip(x.plan_name, planAr(x.plan_name))}</div><div class="col-md-4"><div class="fy-muted small">المدة</div><b>${periodAr(x.period)}</b></div>
      <div class="col-md-4"><div class="fy-muted small">المبلغ</div><b>${fmtMoney(x.amount, x.currency)}</b></div>
      <div class="col-md-6"><div class="fy-muted small">من</div><b>${fmtDate(x.subscription_start_date)}</b></div><div class="col-md-6"><div class="fy-muted small">إلى</div><b>${fmtDate(x.subscription_end_date)}</b></div>
      <div class="col-12 small fy-muted mono">Stripe: ${esc(String(x.provider_payment_id || "—"))} · #${esc(x.invoice_number || "")}</div></div>
    <div class="row g-2 align-items-end border-top pt-3"><div class="col-md-4"><label class="form-label">الإجراء</label><select class="form-select" id="stAct">
      <option value="extend">تمديد</option><option value="activate">تجديد / إعادة تفعيل</option><option value="cancel">إلغاء</option><option value="change_plan">تغيير الباقة</option></select></div>
      <div class="col-md-3"><label class="form-label">الأيام</label><input class="form-control" id="stDays" type="number" value="${x.period === "monthly" ? 30 : 365}"></div>
      <div class="col-md-3"><label class="form-label">الباقة</label><select class="form-select" id="stPlan"><option value="personal">الشخصي</option><option value="business">الأعمال</option><option value="premium">الأعمال+الشخصي</option></select></div>
      <div class="col-md-2"><button class="btn btn-primary w-100" id="stGo">تنفيذ</button></div></div>`, footer: `<button class="btn" data-close>إغلاق</button>` });
  m.$("#stPlan").value = x.plan_name || "personal";
  m.$("#stGo").onclick = (e) => withBtn(e.currentTarget, async () => {
    if (!x.organization_id) return toast("لا توجد منشأة مرتبطة", true);
    const action = m.$("#stAct").value; const body = { action, plan_name: m.$("#stPlan").value };
    if (action === "extend" || action === "activate") body.days = parseInt(m.$("#stDays").value, 10) || 30;
    try { await api(`admin/orgs/${x.organization_id}/subscription`, { method: "PUT", body }); toast("تم التنفيذ"); m.close(); loadSubs(); } catch (err) { toast(err.message, true); }
  });
}

/* Reports */
Pages.reports = {
  title: "تقارير الاشتراكات", pre: "الحالات والمبالغ والمحلي مقابل الدولي",
  async render(c) {
    setActions(`<div class="d-flex gap-2"><input type="date" class="form-control" id="repFrom"><input type="date" class="form-control" id="repTo"><button class="btn btn-primary" id="repGo">عرض</button></div>`);
    $("#repGo").onclick = () => loadReport(c);
    await loadReport(c);
  },
};
async function loadReport(c) {
  const q = new URLSearchParams();
  if ($("#repFrom")?.value) q.set("from", $("#repFrom").value);
  if ($("#repTo")?.value) q.set("to", $("#repTo").value);
  c.innerHTML = loading();
  try {
    const [r, p] = await Promise.all([api(`admin/subscription-requests/report?${q}`).then(D), api(`admin/subscriptions/payment-report?${q}`).then(D)]);
    const st = r.by_status || {};
    c.innerHTML = `<div class="row row-cards">
        <div class="col-sm-6 col-lg-3">${kpi("إجمالي الطلبات", fmtNum(r.total), "receipt", "primary")}</div>
        <div class="col-sm-6 col-lg-3">${kpi("معتمدة", fmtNum(st.approved || 0), "circle-check", "green")}</div>
        <div class="col-sm-6 col-lg-3">${kpi("مدفوعة محلياً", fmtNum(p.local_paid_count || 0), "file-invoice", "azure", "سند + اعتماد")}</div>
        <div class="col-sm-6 col-lg-3">${kpi("مدفوعة دولياً", fmtNum(p.international_paid_count || 0), "credit-card", "yellow", "بطاقات")}</div></div>
      <div class="row row-cards mt-1">
        <div class="col-lg-4">${card("الطلبات حسب الحالة", `<div id="repSt" style="min-height:260px"></div>`)}</div>
        <div class="col-lg-4">${card("توزيع الباقات", `<div id="repPl" style="min-height:260px"></div>`)}</div>
        <div class="col-lg-4">${card("المبالغ حسب العملة", `<table class="table table-sm mb-0"><tbody>
          ${Object.entries(r.amounts_by_currency || {}).map(([k, v]) => `<tr><td>${esc(k)} <span class="small fy-muted">محلي</span></td><td class="text-end fw-bold">${fmtMoney(v, k)}</td></tr>`).join("")}
          ${(p.international_by_currency || []).map((x) => `<tr><td>${esc(x.currency)} <span class="small fy-muted">دولي (${x.count})</span></td><td class="text-end fw-bold">${fmtMoney(x.amount, x.currency)}</td></tr>`).join("") || ""}</tbody></table>`)}</div></div>
      <div class="mt-3">${card(`سجل عمليات الدفع (${fmtNum(p.total || 0)})`, (p.recent_payments || []).length ? `<div class="table-responsive"><table class="table table-vcenter mb-0"><thead><tr><th>الفاتورة</th><th>العميل</th><th>الباقة</th><th>القناة</th><th>المبلغ</th></tr></thead><tbody>
        ${p.recent_payments.map((x) => `<tr><td class="mono">${esc(x.invoice_number || "—")}</td><td>${esc(x.user_name || x.org_name || "—")}</td><td>${chip(x.plan_name, planAr(x.plan_name))}</td>
          <td>${x.channel === "international" ? `${icon("credit-card")} دولي` : `${icon("file-invoice")} محلي`}</td><td class="fw-bold">${fmtMoney(x.amount, x.currency)}</td></tr>`).join("")}</tbody></table></div>` : empty("لا توجد عمليات"))}</div>`;
    const stE = Object.entries(st);
    chart($("#repSt"), { chart: { type: "donut", height: 260 }, labels: stE.map(([k]) => (STATUS[k] || [k])[0]), series: stE.map(([, v]) => Number(v) || 0) });
    const pl = p.plan_distribution || [];
    chart($("#repPl"), { chart: { type: "bar", height: 260 }, plotOptions: { bar: { borderRadius: 6, distributed: true } }, legend: { show: false },
      colors: ["#1E6FD9", "#A01530", "#C9A227"], series: [{ name: "اشتراكات", data: pl.map((x) => x.count) }], xaxis: { categories: pl.map((x) => planAr(x.plan)) } });
  } catch (e) { c.innerHTML = errorBox(e); }
}
