/* Maintenance: the whole app, a whole section, one button, or one feature
   inside a button. Stopped buttons turn red with a wrench in the app, and a
   tap plays the maintenance motion with its sound. */
"use strict";
Pages.maintenance = {
  title: "الصيانة", pre: "إيقاف التطبيق أو قسم أو زر أو ميزة داخل زر",
  async render(c) {
    const [cr, cat] = await Promise.all([api("admin/controls").then(D), api("admin/maintenance/catalog").then(D)]);
    const m = cr.maintenance || {};
    const dis = { personal: new Set(cr.disabled_buttons?.personal || []), business: new Set(cr.disabled_buttons?.business || []) };
    setActions(`<button class="btn btn-primary" id="mtSave">${icon("device-floppy", "me-1")}حفظ وتطبيق فوراً</button>`);
    const level = (id, on, title, hint, ic) => `<div class="col-md-4"><label class="fy-level d-block ${on ? "on" : ""}" data-lv="${id}">
      <div class="d-flex align-items-center gap-2 mb-1"><span class="avatar bg-red-lt text-red">${icon(ic)}</span><div class="fw-bold flex-fill">${title}</div>
      <span class="form-check form-switch m-0"><input class="form-check-input" type="checkbox" id="${id}" ${on ? "checked" : ""}></span></div>
      <div class="small fy-muted">${hint}</div></label></div>`;
    c.innerHTML = `
      <div class="row row-cards">
        ${level("mAll", !!m.all, "التطبيق بالكامل", "يُغلق التطبيق لكل العملاء ويظهر لهم شاشة الصيانة.", "world-off")}
        ${level("mPersonal", !!m.personal, "القسم الشخصي", "يُغلق القسم الشخصي كاملاً.", "user-off")}
        ${level("mBusiness", !!m.business, "قسم الأعمال", "يُغلق قسم الأعمال كاملاً.", "building-off")}
      </div>
      <div class="card mt-3"><div class="card-body"><label class="form-label">رسالة الصيانة للعملاء (اختياري)</label>
        <input class="form-control" id="mMsg" value="${esc(m.message || "")}" placeholder="نقوم بتحسينات وسنعود خلال وقت قصير"></div></div>
      <div class="row row-cards mt-1">${(cat.sections || []).map((s) => `<div class="col-xl-6"><div class="mt-section">
        <div class="mt-head"><span class="avatar ${s.key === "personal" ? "bg-blue-lt" : "bg-primary-lt"}">${icon(s.key === "personal" ? "user" : "building-store")}</span>
          <div class="flex-fill"><div class="fw-bold">${esc(s.ar)}</div><div class="small fy-muted" id="cnt_${s.key}"></div></div>
          <button class="btn btn-sm" data-clear="${s.key}">تشغيل الكل</button></div>
        ${s.buttons.map((b) => `<div class="mt-btn"><div class="mt-row">
            <span class="wrench ${dis[s.key].has(b.key) ? "" : "d-none"}" data-w="${b.key}">${icon("tool")}</span>
            <div class="name">${esc(b.ar)} <span class="small fy-muted ltr">${esc(b.key.split("/").slice(1).join("/"))}</span></div>
            <span class="small ${dis[s.key].has(b.key) ? "mt-stop" : "text-success"}" data-st="${b.key}">${dis[s.key].has(b.key) ? "متوقف" : "يعمل"}</span>
            <span class="form-check form-switch m-0" title="إيقاف الزر"><input class="form-check-input" type="checkbox" data-sec="${s.key}" data-key="${b.key}" ${dis[s.key].has(b.key) ? "checked" : ""}></span></div>
          ${b.features.length ? `<div class="mt-sub">${b.features.map((f) => `<label class="form-selectgroup-item"><input type="checkbox" class="form-selectgroup-input" data-sec="${s.key}" data-key="${f.key}" ${dis[s.key].has(f.key) ? "checked" : ""}>
            <span class="form-selectgroup-label">${icon("tool", "me-1")}${esc(f.ar)}</span></label>`).join("")}</div>` : ""}</div>`).join("")}
      </div></div>`).join("")}</div>
      <div class="alert alert-secondary mt-3">${icon("info-circle", "me-1")}الزر المتوقف يظهر في التطبيق باللون الأحمر مع علامة صيانة، وعند الضغط عليه تظهر حركة الصيانة مع صوت، ولا تُفتح الشاشة. إيقاف زر يوقف كل ميزاته الداخلية. يصل إشعار للعملاء عند الإيقاف والتشغيل.</div>`;
    const sync = () => {
      ["mAll", "mPersonal", "mBusiness"].forEach((id) => $(`[data-lv="${id}"]`).classList.toggle("on", $("#" + id).checked));
      (cat.sections || []).forEach((s) => {
        const n = $$(`input[data-sec="${s.key}"]:checked`).length;
        $(`#cnt_${s.key}`).innerHTML = n ? `<span class="mt-stop">${n} متوقف</span>` : `<span class="text-success">كل الأزرار تعمل</span>`;
      });
      $$("input[data-key]").forEach((i) => {
        const w = $(`[data-w="${i.dataset.key}"]`); const st = $(`[data-st="${i.dataset.key}"]`);
        if (w) w.classList.toggle("d-none", !i.checked);
        if (st) { st.textContent = i.checked ? "متوقف" : "يعمل"; st.className = `small ${i.checked ? "mt-stop" : "text-success"}`; }
      });
    };
    $("#mAll").onchange = () => { if ($("#mAll").checked) { $("#mPersonal").checked = false; $("#mBusiness").checked = false; } sync(); };
    ["mPersonal", "mBusiness"].forEach((id) => ($("#" + id).onchange = () => { if ($("#" + id).checked) $("#mAll").checked = false; sync(); }));
    $$("input[data-key]").forEach((i) => (i.onchange = sync));
    $$("[data-clear]").forEach((b) => (b.onclick = () => { $$(`input[data-sec="${b.dataset.clear}"]`).forEach((i) => (i.checked = false)); sync(); }));
    sync();
    $("#mtSave").onclick = (e) => withBtn(e.currentTarget, async () => {
      const collect = (sec) => $$(`input[data-sec="${sec}"]:checked`).map((i) => i.dataset.key);
      const body = { maintenance: { all: $("#mAll").checked, personal: $("#mPersonal").checked, business: $("#mBusiness").checked, message: $("#mMsg").value.trim() },
        disabled_buttons: { personal: collect("personal"), business: collect("business") } };
      if (body.maintenance.all && !(await confirmBox("صيانة التطبيق بالكامل", "سيُغلق التطبيق لكل العملاء حتى تُلغي الصيانة. متابعة؟", { danger: true, ok: "تفعيل الصيانة" }))) return;
      try { await api("admin/controls", { method: "PUT", body }); toast("تم الحفظ — طُبّق على كل العملاء فوراً"); } catch (err) { toast(err.message, true); }
    });
  },
};
