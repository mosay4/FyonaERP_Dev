/* Plans & offers: prices (USD), per-plan discounts, trial and forced paywall,
   marketing counters. Exchange rates on their own page. */
"use strict";
Pages.plans = {
  title: "الباقات والعروض", pre: "الأسعار الرسمية بالدولار وتتحول تلقائياً لكل العملات",
  async render(c) {
    const [pr, cr] = await Promise.all([api("admin/plans").then(D), api("admin/controls").then(D)]);
    const plans = pr.plans || [];
    const disc = cr.discounts || {};
    const trial = cr.trial || {};
    const urg = cr.urgency_countdown || {}, cnt = cr.subscriber_counter || {};
    c.innerHTML = `
      <div class="row row-cards">${plans.map((p) => {
        const key = p.package_type || String(p.id); const d = disc[key];
        return `<div class="col-md-6 col-xl-4"><div class="card card-md ${p.is_active ? "" : "opacity-75"}">
          <div class="card-status-top bg-${key === "personal" ? "blue" : key === "business" ? "primary" : "yellow"}"></div>
          <div class="card-body text-center">
            <div class="text-uppercase fy-muted fw-bold mb-1">${chip(key, planAr(key))}</div>
            <div class="h2 mb-0">${esc(p.name)}</div><div class="fy-muted small">${esc(p.name_en || "")}</div>
            <div class="display-5 fw-bold my-3 ltr">$${fmtNum(p.price_yearly, 2)}<span class="fs-4 fy-muted"> / سنة</span></div>
            <div class="fy-muted">شهري: $${fmtNum(p.price_monthly, 2)}</div>
            ${d && d.percent ? `<div class="mt-2"><span class="badge bg-red text-white">خصم ${d.percent}%</span> <span class="small fy-muted">${esc(d.starts_on || "")} → ${esc(d.ends_on || "")}</span></div>` : ""}
            <div class="mt-2">${p.is_active ? `<span class="badge bg-green-lt">نشطة</span>` : `<span class="badge bg-secondary-lt">معطلة</span>`}</div>
            <button class="btn btn-primary w-100 mt-3" data-plan="${p.id}">${icon("edit", "me-1")}تعديل السعر والخصم</button>
          </div></div></div>`;
      }).join("") || `<div class="col-12">${card("", empty("لا توجد باقات"))}</div>`}</div>
      <div class="row row-cards mt-1">
        <div class="col-lg-6">${card("الاشتراك التجريبي والإجبار", `
          ${sw("trOn", trial.enabled !== false, "تفعيل الاشتراك التجريبي")}
          <div class="row g-2 my-2"><div class="col-6"><label class="form-label">المدة</label><input class="form-control" id="trValue" type="number" min="1" value="${trial.value ?? trial.hours ?? 24}"></div>
            <div class="col-6"><label class="form-label">الوحدة</label><select class="form-select" id="trUnit">${[["hours", "ساعات"], ["days", "أيام"], ["weeks", "أسابيع"], ["months", "أشهر"]].map(([k, l]) => `<option value="${k}" ${(trial.unit || "hours") === k ? "selected" : ""}>${l}</option>`).join("")}</select></div></div>
          ${sw("forcePaid", !!cr.force_paid_subscription, "إجبار الاشتراك المدفوع", "يُلغي التجريبي: لا يدخل العميل دون اشتراك")}
          <button class="btn btn-primary mt-2" id="saveTrial">${icon("device-floppy", "me-1")}حفظ</button>`)}</div>
        <div class="col-lg-6">${card("عدادات صفحة الباقات (تسويق)", `
          ${sw("urgOn", !!urg.enabled, "عداد تنازلي للعرض")}
          <div class="row g-2 mb-3">${[["urgPersonal", "الشخصي", urg.personal ?? 540], ["urgBusiness", "الأعمال", urg.business ?? 480], ["urgPremium", "أعمال+شخصي", urg.premium ?? 420]].map(([id, l, v]) => `<div class="col-4"><label class="form-label">${l} (ثانية)</label><input class="form-control" id="${id}" type="number" min="60" value="${v}"></div>`).join("")}</div>
          ${sw("cntOn", !!cnt.enabled, "عداد المشتركين")}
          <div class="row g-2">${[["cntBase", "البداية", cnt.base ?? 1240], ["cntStep", "الزيادة", cnt.step ?? 1], ["cntInt", "كل (ثانية)", cnt.interval_seconds ?? 10]].map(([id, l, v]) => `<div class="col-4"><label class="form-label">${l}</label><input class="form-control" id="${id}" type="number" min="1" value="${v}"></div>`).join("")}</div>
          <button class="btn btn-primary mt-3" id="saveMkt">${icon("device-floppy", "me-1")}حفظ</button>`)}</div>
      </div>`;
    $("#forcePaid").onchange = (e) => { if (e.target.checked) $("#trOn").checked = false; };
    $$("[data-plan]").forEach((b) => (b.onclick = () => editPlan(plans.find((p) => String(p.id) === b.dataset.plan), disc)));
    $("#saveTrial").onclick = (e) => withBtn(e.currentTarget, async () => {
      const unit = $("#trUnit").value; const val = Math.max(1, parseInt($("#trValue").value, 10) || 1);
      const mult = { hours: 1, days: 24, weeks: 168, months: 720 }[unit];
      const body = { trial: { enabled: $("#trOn").checked, unit, value: val, hours: val * mult, days: Math.max(1, Math.ceil((val * mult) / 24)) }, force_paid_subscription: $("#forcePaid").checked };
      try { await api("admin/controls", { method: "PUT", body }); toast("تم الحفظ وطُبّق على التطبيق"); } catch (err) { toast(err.message, true); }
    });
    $("#saveMkt").onclick = (e) => withBtn(e.currentTarget, async () => {
      const n = (id, d) => parseInt($(id).value, 10) || d;
      const body = { urgency_countdown: { enabled: $("#urgOn").checked, personal: Math.max(60, n("#urgPersonal", 540)), business: Math.max(60, n("#urgBusiness", 480)), premium: Math.max(60, n("#urgPremium", 420)) },
        subscriber_counter: { enabled: $("#cntOn").checked, base: n("#cntBase", 1240), step: n("#cntStep", 1), interval_seconds: n("#cntInt", 10) } };
      try { await api("admin/controls", { method: "PUT", body }); toast("تم الحفظ"); } catch (err) { toast(err.message, true); }
    });
  },
};

function editPlan(p, disc) {
  const key = p.package_type || String(p.id); const d = disc[key] || {};
  const m = modal({ title: `تعديل باقة ${esc(p.name)}`, body: `
    <div class="row g-2"><div class="col-6"><label class="form-label">الاسم</label><input class="form-control" id="pName" value="${esc(p.name)}"></div>
      <div class="col-6"><label class="form-label">الاسم بالإنجليزي</label><input class="form-control" id="pNameEn" value="${esc(p.name_en || "")}"></div>
      <div class="col-6"><label class="form-label">السعر السنوي ($)</label><input class="form-control" id="pYear" type="number" step="0.01" value="${p.price_yearly || 0}"></div>
      <div class="col-6"><label class="form-label">السعر الشهري ($)</label><input class="form-control" id="pMonth" type="number" step="0.01" value="${p.price_monthly || 0}"></div>
      <div class="col-12"><label class="form-label">الوصف</label><textarea class="form-control" id="pDesc" rows="2">${esc(p.description || "")}</textarea></div></div>
    <div class="border rounded p-3 mt-3"><div class="fw-bold mb-2">${icon("discount", "me-1")}خصم اختياري</div>
      <div class="row g-2"><div class="col-4"><label class="form-label">النسبة %</label><input class="form-control" id="pDisc" type="number" min="0" max="90" value="${d.percent || 0}"></div>
        <div class="col-4"><label class="form-label">من</label><input class="form-control" type="date" id="pDiscS" value="${esc(d.starts_on || "")}"></div>
        <div class="col-4"><label class="form-label">إلى</label><input class="form-control" type="date" id="pDiscE" value="${esc(d.ends_on || "")}"></div></div>
      <div class="form-hint">بعد تاريخ الانتهاء يعود السعر الأصلي تلقائياً، ويُطبّق الخصم على الدفع بالبطاقة أيضاً.</div></div>`,
    footer: `<button class="btn" data-close>إلغاء</button><button class="btn btn-primary" id="pSave">حفظ</button>` });
  m.$("#pSave").onclick = (e) => withBtn(e.currentTarget, async () => {
    try {
      await api(`admin/plans/${p.id}`, { method: "PUT", body: { name: m.$("#pName").value, name_en: m.$("#pNameEn").value,
        price_yearly: parseFloat(m.$("#pYear").value) || 0, price_monthly: parseFloat(m.$("#pMonth").value) || 0, currency: "USD", description: m.$("#pDesc").value } });
      const cur = D(await api("admin/controls")).discounts || {};
      const pct = parseInt(m.$("#pDisc").value, 10) || 0;
      if (pct > 0) cur[key] = { percent: Math.min(90, pct), starts_on: m.$("#pDiscS").value, ends_on: m.$("#pDiscE").value }; else delete cur[key];
      await api("admin/controls", { method: "PUT", body: { discounts: cur } });
      toast("تم حفظ الباقة"); m.close(); render();
    } catch (err) { toast(err.message, true); }
  });
}

Pages.fx = {
  title: "أسعار الصرف", pre: "الريال اليمني (صنعاء / عدن) مقابل الدولار",
  async render(c) {
    setActions(`<button class="btn btn-primary" id="fxRefresh">${icon("refresh", "me-1")}تحديث الأسعار العالمية</button>`);
    $("#fxRefresh").onclick = (e) => withBtn(e.currentTarget, async () => {
      try { const d = D(await api("admin/exchange-rates/refresh", { method: "POST", body: {} })); toast(`تم التحديث (${[d.global_source, d.yemen_source].filter(Boolean).join("، ") || "OK"})`); render(); } catch (err) { toast(err.message, true); }
    });
    const rows = D(await api("admin/exchange-rates")) || [];
    const get = (code) => rows.find((x) => x.currency_code === code) || {};
    const box = (code, title) => { const r = get(code); const p = code === "YER_OLD" ? "s" : "a";
      return card(title, `<div class="row g-2">${[["buy", "شراء", r.buy_rate], ["sell", "بيع", r.sell_rate], ["avg", "متوسط", r.average_rate]].map(([k, l, v]) => `<div class="col-4"><label class="form-label">${l}</label><input class="form-control" id="fx_${p}_${k}" type="number" step="0.01" value="${v > 0 ? v : ""}"></div>`).join("")}</div>
        <div class="d-flex justify-content-between align-items-center mt-3"><span class="small fy-muted">آخر تحديث: ${fmtDT(r.updated_at || r.created_at)}</span><button class="btn btn-primary" data-fx="${code}">حفظ</button></div>`); };
    c.innerHTML = `<div class="row row-cards"><div class="col-lg-6">${box("YER_OLD", "صنعاء (الريال القديم)")}</div><div class="col-lg-6">${box("YER_NEW", "عدن (الريال الجديد)")}</div></div>
      <div class="alert alert-secondary mt-3">${icon("info-circle", "me-1")}تُكتب القيم كريال مقابل 1 دولار، وتُستخدم في عرض الباقات والدفع بالبطاقة.</div>`;
    $$("[data-fx]").forEach((b) => (b.onclick = () => withBtn(b, async () => {
      const code = b.dataset.fx; const p = code === "YER_OLD" ? "s" : "a"; const v = (k) => parseFloat($(`#fx_${p}_${k}`).value);
      if (!(v("buy") > 0 && v("sell") > 0 && v("avg") > 0)) return toast("أدخل الشراء والبيع والمتوسط", true);
      try { await api("admin/exchange-rates", { method: "POST", body: { currency_code: code, base_currency: "USD", buy_rate: v("buy"), sell_rate: v("sell"), average_rate: v("avg") } }); toast("تم الحفظ"); } catch (err) { toast(err.message, true); }
    })));
  },
};
