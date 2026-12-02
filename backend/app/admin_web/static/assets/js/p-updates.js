/* «إدارة التحديثات» (round 2): releases per platform — optional or forced,
   AR/EN «what's new» bullets, staged rollout, halting a bad version, and the
   Windows package served from the FYONA server with its SHA-256. */
"use strict";
const UP_PLATFORMS = [["android", "أندرويد", "brand-android"], ["ios", "iOS", "brand-apple"], ["windows", "ويندوز", "brand-windows"]];
let upPlatform = "android";
const upKind = (k) => k === "forced" ? `<span class="badge bg-red-lt">${icon("alert-octagon")} إجباري</span>` : `<span class="badge bg-blue-lt">${icon("info-circle")} اختياري</span>`;
const upStatus = (r) => r.status === "halted" ? `<span class="badge bg-secondary-lt">${icon("player-pause")} موقوف</span>` : `<span class="badge bg-green-lt">${icon("player-play")} منشور</span>`;
const fmtSize = (n) => n > 1048576 ? `${fmtNum(n / 1048576, 1)} MB` : `${fmtNum(n / 1024, 0)} KB`;

Pages.updates = {
  title: "إدارة التحديثات", pre: "أندرويد · iOS · ويندوز — اختياري، إجباري، وطرح تدريجي",
  async render(c, args) {
    if (args.p) upPlatform = args.p;
    setActions(`<button class="btn btn-primary" id="upNew">${icon("plus", "me-1")}إصدار جديد</button>`);
    $("#upNew").onclick = () => releaseEditor(null);
    const d = D(await api("admin/app-releases"));
    const all = d.releases || [];
    const rows = all.filter((r) => r.platform === upPlatform);
    const live = rows.filter((r) => r.status === "active");
    const top = live.sort((a, b) => b.build - a.build)[0];
    c.innerHTML = `
      ${tabs("upTabs", UP_PLATFORMS.map(([k, l, ic]) => [k, `${l} (${all.filter((r) => r.platform === k).length})`, ic]), upPlatform)}
      <div class="row row-cards mb-3">
        <div class="col-sm-6 col-xl-3">${kpi("آخر إصدار منشور", top ? `<span class="ltr">${esc(top.version)}</span>` : "—", "rocket", "primary", top ? `بناء ${top.build}` : "لا يوجد")}</div>
        <div class="col-sm-6 col-xl-3">${kpi("نسبة الطرح", top ? `${top.rollout}%` : "—", "chart-donut-3", "azure", top ? (top.rollout < 100 ? "طرح تدريجي" : "لكل المستخدمين") : "")}</div>
        <div class="col-sm-6 col-xl-3">${kpi("نوع التحديث", top ? (top.kind === "forced" ? "إجباري" : "اختياري") : "—", "shield-up", top && top.kind === "forced" ? "red" : "green", "")}</div>
        <div class="col-sm-6 col-xl-3">${kpi("إصدارات موقوفة", fmtNum(rows.filter((r) => r.status === "halted").length), "player-pause", "orange", "لا تُعرض على أحد")}</div>
      </div>
      <div class="alert alert-info">${icon("info-circle", "me-1")}
        لا يتوقف التطبيق أبداً إذا فشل فحص التحديث أو كان الجهاز بدون إنترنت. بيانات العميل وقواعده المشفرة وجلسته والمزامنة المعلقة تبقى كما هي بعد التحديث،
        وتظهر نافذة «ما الجديد» مرة واحدة لكل إصدار. ${upPlatform === "windows" ? "ويندوز: ارفع الحزمة هنا — يتحقق التطبيق من البصمة SHA-256 والحجم قبل التثبيت." : upPlatform === "android" ? "أندرويد: تحديث داخل التطبيق من Google Play (مرن للاختياري، فوري للإجباري)." : "iOS: يُفتح التطبيق على صفحة App Store."}</div>
      <div class="card">${rows.length ? `<div class="table-responsive"><table class="table table-vcenter card-table">
        <thead><tr><th>الإصدار</th><th>النوع</th><th>الطرح</th><th>الحالة</th><th>ما الجديد</th>${upPlatform === "windows" ? "<th>الحزمة</th>" : ""}<th>التاريخ</th><th></th></tr></thead>
        <tbody>${rows.sort((a, b) => b.build - a.build).map((r) => `<tr>
          <td><b class="ltr">${esc(r.version)}</b><div class="small fy-muted">بناء ${r.build}</div></td>
          <td>${upKind(r.kind)}</td>
          <td><div class="d-flex align-items-center gap-2"><b>${r.rollout}%</b><div class="fy-meter"><span style="width:${r.rollout}%"></span></div></div></td>
          <td>${upStatus(r)}</td>
          <td class="small">${(r.notes_ar || []).slice(0, 2).map((n) => `• ${esc(n)}`).join("<br>") || `<span class="fy-muted">—</span>`}</td>
          ${upPlatform === "windows" ? `<td class="small">${r.package ? `${fmtSize(r.package.size)}<div class="mono fy-muted">${esc(r.package.sha256.slice(0, 12))}…</div>` : `<span class="text-danger">لم تُرفع</span>`}</td>` : ""}
          <td class="small">${fmtDate(r.created_at)}</td>
          <td><div class="d-flex flex-wrap gap-1">
            <button class="btn btn-sm" data-edit="${r.id}">${icon("edit")}تعديل</button>
            ${r.platform === "windows" ? `<button class="btn btn-sm" data-pkg="${r.id}">${icon("upload")}الحزمة</button>` : ""}
            <button class="btn btn-sm ${r.status === "halted" ? "btn-success" : "btn-outline-danger"}" data-halt="${r.id}">${icon(r.status === "halted" ? "player-play" : "player-pause")}${r.status === "halted" ? "استئناف" : "إيقاف"}</button>
            <button class="btn btn-sm btn-ghost-danger" data-del="${r.id}" aria-label="حذف">${icon("trash")}</button></div></td></tr>`).join("")}</tbody></table></div>`
        : `<div class="card-body">${empty("لا توجد إصدارات لهذه المنصة بعد — أضف أول إصدار", "cloud-download")}</div>`}</div>`;
    onTabs("upTabs", (t) => go("updates", { p: t }));
    const byId = (id) => all.find((r) => r.id === id);
    $$("[data-edit]").forEach((b) => (b.onclick = () => releaseEditor(byId(b.dataset.edit))));
    $$("[data-pkg]").forEach((b) => (b.onclick = () => packageUpload(byId(b.dataset.pkg))));
    $$("[data-halt]").forEach((b) => (b.onclick = async () => {
      const r = byId(b.dataset.halt); const halt = r.status !== "halted";
      if (halt && !(await confirmBox("إيقاف الإصدار", `لن يُعرض ${esc(r.version)} على أي جهاز بعد الآن، ومن ثبّته يُطلب منه الانتقال لإصدار سليم أحدث إن وُجد.`, { danger: true, ok: "إيقاف" }))) return;
      try { await api(`admin/app-releases/${r.id}`, { method: "PUT", body: { status: halt ? "halted" : "active" } }); toast(halt ? "تم إيقاف الإصدار" : "عاد الإصدار للنشر"); render(); } catch (e) { toast(e.message, true); }
    }));
    $$("[data-del]").forEach((b) => (b.onclick = async () => {
      if (!(await confirmBox("حذف الإصدار", "يُحذف السجل وحزمته (إن وجدت). لا يؤثر على الأجهزة المثبّت عليها.", { danger: true, ok: "حذف" }))) return;
      try { await api(`admin/app-releases/${b.dataset.del}`, { method: "DELETE" }); toast("تم الحذف"); render(); } catch (e) { toast(e.message, true); }
    }));
  },
};

function releaseEditor(r) {
  const isNew = !r;
  const v = r || { platform: upPlatform, kind: "optional", rollout: 100, notes_ar: [], notes_en: [] };
  const m = modal({
    title: isNew ? "إصدار جديد" : `تعديل ${esc(v.version)}`, size: "lg",
    body: `<div class="row g-3">
      ${isNew ? `<div class="col-12"><label class="form-label">المنصة</label><div class="form-selectgroup form-selectgroup-pills">${UP_PLATFORMS.map(([k, l, ic]) => `<label class="form-selectgroup-item"><input type="radio" name="rePlat" value="${k}" class="form-selectgroup-input" ${k === v.platform ? "checked" : ""}><span class="form-selectgroup-label">${icon(ic)}${l}</span></label>`).join("")}</div></div>
      <div class="col-6"><label class="form-label">رقم الإصدار</label><input class="form-control ltr" id="reVer" placeholder="1.4.134" inputmode="decimal"></div>
      <div class="col-6"><label class="form-label">رقم البناء</label><input class="form-control ltr" id="reBuild" type="number" min="1" placeholder="6200"></div>` : ""}
      <div class="col-12"><label class="form-label">نوع التحديث</label><div class="form-selectgroup form-selectgroup-boxes">
        <label class="form-selectgroup-item"><input type="radio" name="reKind" value="optional" class="form-selectgroup-input" ${v.kind !== "forced" ? "checked" : ""}><span class="form-selectgroup-label">${icon("info-circle")}<span><b>اختياري</b><br><small class="fy-muted">يظهر للعميل ويمكنه التأجيل</small></span></span></label>
        <label class="form-selectgroup-item"><input type="radio" name="reKind" value="forced" class="form-selectgroup-input" ${v.kind === "forced" ? "checked" : ""}><span class="form-selectgroup-label">${icon("alert-octagon")}<span><b>إجباري</b><br><small class="fy-muted">نافذة لا تُغلق حتى يحدّث (بدون إنترنت ما يتوقف شغله)</small></span></span></label></div></div>
      <div class="col-12"><label class="form-label">نسبة الطرح التدريجي: <b id="reRollV">${v.rollout}%</b></label><input type="range" class="form-range" id="reRoll" min="0" max="100" step="5" value="${v.rollout}">
        <div class="form-hint">ابدأ بـ 10% ثم وسّع — نفس الجهاز يبقى داخل المرحلة عند التوسيع.</div></div>
      <div class="col-md-6"><label class="form-label">ما الجديد (عربي) — نقطة في كل سطر</label><textarea class="form-control" id="reAr" rows="5" placeholder="سرعة أعلى في الفواتير&#10;إصلاح مشكلة المزامنة">${esc((v.notes_ar || []).join("\n"))}</textarea></div>
      <div class="col-md-6"><label class="form-label">What's new (English)</label><textarea class="form-control ltr" id="reEn" rows="5" dir="ltr">${esc((v.notes_en || []).join("\n"))}</textarea></div>
      <div class="col-12" id="reStoreWrap"><label class="form-label">رابط المتجر (اختياري)</label><input class="form-control ltr" id="reStore" value="${esc(v.store_url || "")}" placeholder="https://apps.apple.com/app/…"></div>
    </div>`,
    footer: `<button class="btn" data-close>إلغاء</button><button class="btn btn-primary" id="reSave">${icon("device-floppy", "me-1")}${isNew ? "نشر" : "حفظ"}</button>`,
  });
  m.$("#reRoll").oninput = (e) => (m.$("#reRollV").textContent = `${e.target.value}%`);
  m.$("#reSave").onclick = (e) => withBtn(e.currentTarget, async () => {
    const body = {
      kind: m.el.querySelector('input[name="reKind"]:checked').value, rollout: +m.$("#reRoll").value,
      notes_ar: m.$("#reAr").value, notes_en: m.$("#reEn").value, store_url: m.$("#reStore").value.trim() || null,
    };
    try {
      if (isNew) {
        Object.assign(body, { platform: m.el.querySelector('input[name="rePlat"]:checked').value, version: m.$("#reVer").value.trim(), build: +m.$("#reBuild").value });
        if (!body.version || !body.build) return toast("اكتب رقم الإصدار ورقم البناء", true);
        if (body.kind === "forced" && !(await confirmBox("تحديث إجباري", "كل من في نسبة الطرح تظهر له نافذة لا تُغلق حتى يحدّث. إذا كان الجهاز بدون إنترنت ما يتوقف شغله.", { ok: "متابعة" }))) return;
        const d = D(await api("admin/app-releases", { method: "POST", body }));
        m.close(); toast("تم نشر الإصدار"); upPlatform = body.platform;
        if (body.platform === "windows") return packageUpload(d.release);
      } else {
        await api(`admin/app-releases/${v.id}`, { method: "PUT", body }); m.close(); toast("تم الحفظ");
      }
      render();
    } catch (err) { toast(err.message, true); }
  });
}

function packageUpload(r) {
  const m = modal({
    title: `حزمة ويندوز — ${esc(r.version)}`, size: "sm",
    body: `<label class="form-label">ملف التثبيت (exe / msix)</label><input type="file" class="form-control" id="pkFile" accept=".exe,.msix">
      <div class="form-hint">${icon("shield-lock")} يحسب الخادم البصمة SHA-256 ويتحقق منها التطبيق قبل التشغيل. الحد 400 ميجا.</div>
      ${r.package ? `<div class="alert alert-secondary mt-2 mb-0 small">الحالية: ${fmtSize(r.package.size)} · <span class="mono">${esc(r.package.sha256.slice(0, 16))}…</span></div>` : ""}`,
    footer: `<button class="btn" data-close>لاحقاً</button><button class="btn btn-primary" id="pkGo">${icon("upload", "me-1")}رفع</button>`,
  });
  m.$("#pkGo").onclick = (e) => withBtn(e.currentTarget, async () => {
    const f = m.$("#pkFile").files[0]; if (!f) return toast("اختر الملف", true);
    const form = new FormData(); form.append("package", f);
    try { await api(`admin/app-releases/${r.id}/package`, { method: "POST", form, timeout: 600000 }); m.close(); toast("تم رفع الحزمة"); render(); } catch (err) { toast(err.message, true); }
  });
}
