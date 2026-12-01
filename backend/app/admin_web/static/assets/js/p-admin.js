/* Administration: company banks & operations, staff & permissions,
   notification e-mails, update management (round 2). */
"use strict";
Pages.accounting = {
  title: "المحاسبة الإدارية", pre: "بنوك الشركة والإيرادات والعمليات — كل عملة منفصلة",
  async render(c, args) {
    const tab = args.tab || "banks";
    setActions(`<button class="btn" id="opIn">${icon("arrow-down-circle", "me-1 text-green")}إيداع</button><button class="btn" id="opOut">${icon("arrow-up-circle", "me-1 text-red")}صرفية</button><button class="btn btn-primary" id="bkNew">${icon("plus", "me-1")}بنك جديد</button>`);
    const banks = D(await api("admin/accounting/banks")).banks || [];
    $("#opIn").onclick = () => operation("deposit", banks);
    $("#opOut").onclick = () => operation("withdraw", banks);
    $("#bkNew").onclick = newBank;
    c.innerHTML = `${tabs("acTabs", [["banks", "البنوك", "building-bank"], ["entries", "إيرادات الاشتراكات", "receipt"], ["ops", "الإيداعات والصرفيات", "arrows-exchange"]], tab)}<div id="acBody">${loading()}</div>`;
    onTabs("acTabs", (t) => go("accounting", { tab: t }));
    const b = $("#acBody");
    const bq = args.bank ? `&bank_id=${encodeURIComponent(args.bank)}` : "";
    const bankSel = args.bank ? banks.find((x) => x.id === args.bank) : null;
    const filt = bankSel ? `<div class="alert alert-info d-flex align-items-center">${icon("filter", "me-2")}<span class="flex-fill">البنك: <b>${esc(bankSel.bank_name)}</b></span><a href="#/accounting?tab=${tab}" class="btn btn-sm">إلغاء التصفية</a></div>` : "";
    if (tab === "banks") {
      b.innerHTML = `<div class="row row-cards">${banks.map((k) => `<div class="col-md-6 col-xl-4"><div class="card">
        <div class="card-body"><div class="d-flex align-items-center gap-2 mb-3"><span class="avatar bg-primary-lt">${icon(k.is_system ? "brand-stripe" : "building-bank")}</span>
          <div class="flex-fill"><div class="fw-bold">${esc(k.bank_name)}</div><div class="small fy-muted">${esc(k.account_holder_name || "")} ${k.account_number ? "· " + esc(k.account_number) : ""}</div></div>
          ${k.is_active ? "" : `<span class="badge bg-secondary-lt">موقوف</span>`}</div>
          ${(k.currencies || []).map((x) => `<div class="d-flex justify-content-between border-top py-2"><span class="fw-bold">${esc(x.currency)}</span>
            <span class="text-end"><span class="h3 m-0">${fmtNum(x.balance, 2)}</span><div class="small fy-muted">إيراد ${fmtNum(x.booked, 2)} · داخل ${fmtNum(x.ops_in, 2)} · خارج ${fmtNum(x.ops_out, 2)}</div></span></div>`).join("") || `<div class="fy-muted">لا يوجد رصيد</div>`}</div>
        <div class="card-footer d-flex gap-2"><a class="btn btn-sm flex-fill" href="#/accounting?tab=entries&bank=${k.id}">الإيرادات</a><a class="btn btn-sm flex-fill" href="#/accounting?tab=ops&bank=${k.id}">العمليات</a></div></div></div>`).join("") || `<div class="col-12">${card("", empty("لا توجد بنوك"))}</div>`}</div>`;
    } else if (tab === "entries") {
      const rows = D(await api(`admin/accounting/entries?limit=300${bq}`)).entries || [];
      b.innerHTML = filt + card(`الإيرادات (${rows.length})`, rows.length ? `<div class="table-responsive"><table class="table table-vcenter card-table"><thead><tr><th>العميل</th><th>الباقة</th><th>البنك</th><th class="text-end">المبلغ</th><th>التاريخ</th></tr></thead><tbody>
        ${rows.map((r) => `<tr><td>${r.user_id ? `<a href="#/customers/${r.user_id}">${esc(r.user_name || r.org_name || "—")}</a>` : esc(r.org_name || "—")}</td><td>${chip(String(r.plan_name || "").toLowerCase(), `${planAr(r.plan_name)} · ${periodAr(r.period)}`)}</td>
          <td>${esc(r.bank_name || "—")}</td><td class="text-end fw-bold ltr">${fmtMoney(r.amount, r.currency)}</td><td class="text-nowrap small">${fmtDT(r.created_at)}</td></tr>`).join("")}</tbody></table></div>` : empty("لا توجد إيرادات"), "", "p-0");
    } else {
      const rows = D(await api(`admin/accounting/operations?limit=300${bq}`)).operations || [];
      b.innerHTML = filt + card(`العمليات (${rows.length})`, rows.length ? `<div class="table-responsive"><table class="table table-vcenter card-table"><thead><tr><th>النوع</th><th>البنك</th><th>البيان</th><th class="text-end">المبلغ</th><th>بواسطة</th><th>التاريخ</th></tr></thead><tbody>
        ${rows.map((o) => `<tr><td>${o.type === "withdraw" ? `<span class="badge bg-red-lt">صرفية</span>` : `<span class="badge bg-green-lt">إيداع</span>`}</td><td>${esc(o.bank_name || "—")}</td>
          <td>${esc(o.description || "")}${o.person_name ? `<div class="small fy-muted">${esc(o.person_name)}</div>` : ""}</td><td class="text-end fw-bold ltr ${o.type === "withdraw" ? "text-red" : "text-green"}">${o.type === "withdraw" ? "−" : "+"}${fmtMoney(o.amount, o.currency)}</td>
          <td class="small">${esc(o.created_by_name || "—")}</td><td class="text-nowrap small">${fmtDT(o.created_at)}</td></tr>`).join("")}</tbody></table></div>` : empty("لا توجد عمليات"), "", "p-0");
    }
  },
};

function operation(type, banks) {
  const live = banks.filter((b) => b.is_active);
  const m = modal({ title: type === "withdraw" ? "صرفية من بنك" : "إيداع في بنك", body: `
    <div class="row g-2"><div class="col-12"><label class="form-label">البنك</label><select class="form-select" id="opBank">${live.map((b) => `<option value="${b.id}">${esc(b.bank_name)}</option>`).join("")}</select></div>
      <div class="col-7"><label class="form-label">المبلغ</label><input class="form-control" id="opAmt" type="number" step="0.01" min="0.01"></div>
      <div class="col-5"><label class="form-label">العملة</label><select class="form-select" id="opCur"></select></div>
      <div class="col-12"><label class="form-label">${type === "withdraw" ? "المستلم" : "المودِع"}</label><input class="form-control" id="opPerson"></div>
      <div class="col-12"><label class="form-label">البيان</label><input class="form-control" id="opDesc"></div></div>
    <div class="small fy-muted mt-2" id="opAvail"></div>`,
    footer: `<button class="btn" data-close>إلغاء</button><button class="btn ${type === "withdraw" ? "btn-danger" : "btn-success"}" id="opGo">تنفيذ</button>` });
  const fill = () => { const b = live.find((x) => x.id === m.$("#opBank").value) || {}; const curs = (b.currencies || []).map((x) => x.currency); if (!curs.length) curs.push(b.currency || "USD");
    m.$("#opCur").innerHTML = [...new Set([...curs, "USD", "SAR", "YER"])].map((x) => `<option>${esc(x)}</option>`).join(""); avail(); };
  const avail = () => { const b = live.find((x) => x.id === m.$("#opBank").value) || {}; const x = (b.currencies || []).find((y) => y.currency === m.$("#opCur").value); m.$("#opAvail").textContent = `الرصيد المتاح: ${fmtNum(x ? x.balance : 0, 2)} ${m.$("#opCur").value}`; };
  m.$("#opBank").onchange = fill; m.$("#opCur").onchange = avail; fill();
  m.$("#opGo").onclick = (e) => withBtn(e.currentTarget, async () => {
    const amount = parseFloat(m.$("#opAmt").value); if (!(amount > 0)) return toast("أدخل مبلغاً صحيحاً", true);
    try { await api("admin/accounting/operations", { method: "POST", body: { bank_id: m.$("#opBank").value, type, amount, currency: m.$("#opCur").value, person_name: m.$("#opPerson").value, description: m.$("#opDesc").value } });
      toast("تم تنفيذ العملية"); m.close(); go("accounting", { tab: "ops" }); } catch (err) { toast(err.message, true); }
  });
}

function newBank() {
  const m = modal({ title: "بنك جديد للشركة", body: `<div class="row g-2">
    <div class="col-md-6"><label class="form-label">اسم البنك</label><input class="form-control" id="nbName"></div>
    <div class="col-md-6"><label class="form-label">اسم صاحب الحساب</label><input class="form-control" id="nbHolder"></div>
    <div class="col-md-6"><label class="form-label">رقم الحساب</label><input class="form-control ltr" id="nbNum"></div>
    <div class="col-md-6"><label class="form-label">IBAN</label><input class="form-control ltr" id="nbIban"></div>
    <div class="col-md-4"><label class="form-label">الدولة</label><input class="form-control" id="nbCountry" value="YE"></div>
    <div class="col-md-4"><label class="form-label">العملة</label><select class="form-select" id="nbCur">${["USD", "YER", "SAR", "AED", "EUR"].map((x) => `<option>${x}</option>`).join("")}</select></div>
    <div class="col-md-4"><label class="form-label">الرصيد الافتتاحي</label><input class="form-control" id="nbOpen" type="number" step="0.01" value="0"></div>
    <div class="col-12"><label class="form-label">ملاحظات</label><input class="form-control" id="nbNotes"></div></div>`,
    footer: `<button class="btn" data-close>إلغاء</button><button class="btn btn-primary" id="nbSave">حفظ</button>` });
  m.$("#nbSave").onclick = (e) => withBtn(e.currentTarget, async () => {
    const v = (id) => m.$(id).value.trim(); if (!v("#nbName")) return toast("اكتب اسم البنك", true);
    try { await api("admin/accounting/banks", { method: "POST", body: { bank_name: v("#nbName"), account_holder_name: v("#nbHolder"), account_number: v("#nbNum"), iban: v("#nbIban"), country: v("#nbCountry") || "YE", currency: v("#nbCur"), opening_balance: parseFloat(v("#nbOpen")) || 0, notes: v("#nbNotes") } });
      toast("تمت إضافة البنك"); m.close(); render(); } catch (err) { toast(err.message, true); }
  });
}

const PERM_AR = { dashboard: "لوحة المعلومات", plans: "الباقات", subscription_requests: "طلبات الاشتراك", accounting: "المحاسبة", api_keys: "مفاتيح API", notifications: "الإشعارات", trash: "المحذوفات",
  export: "التصدير", organizations: "العملاء والمنشآت", settings: "الإعدادات", admin_settings: "إعدادات اللوحة", admin_controls: "التحكم بالتطبيق", currencies: "العملات", banners: "اللافتات",
  admin_users: "المستخدمون", admin_roles: "الأدوار", branches: "الفروع", modules: "الوحدات", audit: "السجل", email: "البريد", backups: "النسخ الاحتياطي", maintenance: "الصيانة", health: "حالة النظام",
  system: "النظام", admin_permissions: "صلاحيات الموظفين", exchange_rates: "أسعار الصرف", personal_finance: "المالية الشخصية", suggestions: "الاقتراحات والدعم" };
const ACT_AR = { create: "إضافة", read: "عرض", update: "تعديل", delete: "حذف" };

Pages.staff = {
  title: "الموظفون والصلاحيات", pre: "حسابات فريق الإدارة وما يستطيع كل موظف فعله",
  async render(c) {
    setActions(`<button class="btn btn-primary" id="stNew">${icon("user-plus", "me-1")}موظف جديد</button>`);
    $("#stNew").onclick = newStaff;
    const [u, cat] = await Promise.all([api("admin/admin-permissions").then(D), api("admin/admin-permissions/catalog").then(D)]);
    const all = Object.values(cat.catalog || {}).reduce((n, a) => n + a.length, 0);
    c.innerHTML = card(`فريق الإدارة (${(u.users || []).length})`, `<div class="table-responsive"><table class="table table-vcenter card-table"><thead><tr><th>الموظف</th><th>الصلاحيات</th><th></th></tr></thead><tbody>
      ${(u.users || []).map((x) => `<tr><td><div class="d-flex align-items-center gap-2"><span class="avatar bg-primary-lt">${esc((x.full_name || x.email || "?").charAt(0))}</span><div><div class="fw-bold">${esc(x.full_name || "—")}</div><div class="small fy-muted ltr">${esc(x.email)}</div></div></div></td>
        <td>${x.admin_permissions.length >= all ? `<span class="badge bg-green-lt">كاملة</span>` : `<span class="badge bg-blue-lt">${x.admin_permissions.length} من ${all}</span>`}</td>
        <td class="text-end"><button class="btn btn-sm" data-perm="${x.id}">${icon("key", "me-1")}الصلاحيات</button></td></tr>`).join("")}</tbody></table></div>`, "", "p-0");
    $$("[data-perm]").forEach((b) => (b.onclick = () => editPerms((u.users || []).find((x) => x.id === b.dataset.perm), cat.catalog || {})));
  },
};

function editPerms(user, catalog) {
  const have = new Set(user.admin_permissions || []);
  const m = modal({ size: "lg", title: `صلاحيات ${esc(user.full_name || user.email)}`, body: `
    <div class="d-flex gap-2 mb-3"><button class="btn btn-sm" id="pAll">تحديد الكل</button><button class="btn btn-sm" id="pRead">عرض فقط</button><button class="btn btn-sm" id="pNone">إلغاء الكل</button></div>
    <div class="table-responsive"><table class="table table-sm"><thead><tr><th>القسم</th>${Object.values(ACT_AR).map((a) => `<th class="text-center">${a}</th>`).join("")}</tr></thead><tbody>
    ${Object.entries(catalog).map(([r, acts]) => `<tr><td>${esc(PERM_AR[r] || r)}</td>${Object.keys(ACT_AR).map((a) => `<td class="text-center">${acts.includes(a) ? `<input type="checkbox" class="form-check-input" data-r="${r}" data-a="${a}" ${have.has(`${r}:${a}`) ? "checked" : ""}>` : ""}</td>`).join("")}</tr>`).join("")}</tbody></table></div>
    <div class="border-top pt-3 mt-2">${sw("pAdmin", true, "موظف إدارة", "إلغاء التحديد يزيل صلاحية الدخول للوحة نهائياً")}</div>`,
    footer: `<button class="btn" data-close>إلغاء</button><button class="btn btn-primary" id="pSave">حفظ</button>` });
  const boxes = () => [...m.el.querySelectorAll("input[data-r]")];
  m.$("#pAll").onclick = () => boxes().forEach((i) => (i.checked = true));
  m.$("#pNone").onclick = () => boxes().forEach((i) => (i.checked = false));
  m.$("#pRead").onclick = () => boxes().forEach((i) => (i.checked = i.dataset.a === "read"));
  m.$("#pSave").onclick = (e) => withBtn(e.currentTarget, async () => {
    const map = {}; boxes().filter((i) => i.checked).forEach((i) => (map[i.dataset.r] = [...(map[i.dataset.r] || []), i.dataset.a]));
    const isAdmin = m.$("#pAdmin").checked;
    if (!isAdmin && !(await confirmBox("إزالة من فريق الإدارة", "لن يستطيع هذا الموظف دخول لوحة التحكم.", { danger: true, ok: "إزالة" }))) return;
    try { await api(`admin/admin-permissions/${user.id}`, { method: "PUT", body: { is_platform_admin: isAdmin, permissions: Object.entries(map).map(([resource, actions]) => ({ resource, actions })) } });
      toast("تم حفظ الصلاحيات"); m.close(); render(); } catch (err) { toast(err.message, true); }
  });
}

function newStaff() {
  const m = modal({ title: "موظف إدارة جديد", body: `<div class="row g-2">
    <div class="col-12"><label class="form-label">الاسم</label><input class="form-control" id="sfName"></div>
    <div class="col-12"><label class="form-label">البريد</label><input class="form-control ltr" id="sfEmail" type="email"></div>
    <div class="col-12"><label class="form-label">كلمة المرور (8 أحرف على الأقل)</label><input class="form-control ltr" id="sfPass" type="password" autocomplete="new-password"></div>
    <div class="col-12"><label class="form-label">مسؤول عن</label><select class="form-select" id="sfSec"><option value="all">القسمين</option><option value="personal">القسم الشخصي</option><option value="business">قسم الأعمال</option></select></div></div>`,
    footer: `<button class="btn" data-close>إلغاء</button><button class="btn btn-primary" id="sfSave">إضافة</button>` });
  m.$("#sfSave").onclick = (e) => withBtn(e.currentTarget, async () => {
    const name = m.$("#sfName").value.trim(), email = m.$("#sfEmail").value.trim(), pass = m.$("#sfPass").value;
    if (!name || !email || pass.length < 8) return toast("أكمل البيانات (كلمة المرور 8 أحرف على الأقل)", true);
    try { await api("admin/users", { method: "POST", body: { full_name: name, email, password: pass, role: "admin", is_platform_admin: true, admin_section: m.$("#sfSec").value } });
      toast("تمت إضافة الموظف"); m.close(); render(); } catch (err) { toast(err.message, true); }
  });
}

Pages.notify_emails = {
  title: "إيميلات الإشعارات", pre: "تصل إليها تنبيهات طلبات الاشتراك الجديدة",
  async render(c) {
    let list = (D(await api("admin/notify-emails")).emails || []).slice();
    const paint = () => {
      c.innerHTML = card("المستلمون", `<div class="input-group mb-3"><input class="form-control ltr" id="neNew" type="email" placeholder="name@example.com"><button class="btn btn-primary" id="neAdd">${icon("plus", "me-1")}إضافة</button></div>
        ${list.length ? `<div class="list-group">${list.map((e, i) => `<div class="list-group-item d-flex align-items-center"><span class="flex-fill ltr text-start">${esc(e)}</span><button class="btn btn-sm btn-ghost-danger" data-rm="${i}">${icon("trash")}</button></div>`).join("")}</div>` : empty("لا توجد إيميلات", "mail-off")}
        <button class="btn btn-primary mt-3" id="neSave">${icon("device-floppy", "me-1")}حفظ</button>`);
      $("#neAdd").onclick = () => { const v = $("#neNew").value.trim().toLowerCase(); if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(v)) return toast("بريد غير صحيح", true); if (!list.includes(v)) list.push(v); paint(); };
      $("#neNew").onkeydown = (e) => { if (e.key === "Enter") $("#neAdd").click(); };
      $$("[data-rm]").forEach((b) => (b.onclick = () => { list.splice(+b.dataset.rm, 1); paint(); }));
      $("#neSave").onclick = (e) => withBtn(e.currentTarget, async () => { try { list = D(await api("admin/notify-emails", { method: "PUT", body: { emails: list } })).emails || list; toast("تم الحفظ"); paint(); } catch (err) { toast(err.message, true); } });
    };
    paint();
  },
};

Pages.updates = Pages.updates || {
  title: "إدارة التحديثات", pre: "إصدارات أندرويد و iOS و Windows",
  async render(c) {
    c.innerHTML = card("", empty("قسم إدارة التحديثات يُفعَّل في الجولة الثانية (التحديث الاختياري والإجباري، الطرح التدريجي، إيقاف الإصدار، ونافذة ما الجديد).", "cloud-download"));
  },
};
