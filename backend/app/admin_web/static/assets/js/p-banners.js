/* Advertising banners: one editor for both sections (Personal, Business or
   both), live phone preview, accurate daily statistics and ad-space pricing. */
"use strict";
const AUD = [["personal", "القسم الشخصي", "user"], ["business", "قسم الأعمال", "building-store"], ["both", "القسمين معاً", "layers-intersect"]];

Pages.banners = {
  title: "اللافتات الإعلانية", pre: "اعرض لافتة للقسم الشخصي أو الأعمال أو للقسمين",
  async render(c, args, sub) {
    if (sub && sub[0]) return bannerInsights(c, sub[0], parseInt(args.days || "30", 10));
    setActions(`<button class="btn" id="bnPrice">${icon("coin", "me-1")}أسعار الإيجار</button><button class="btn btn-primary" id="bnNew">${icon("plus", "me-1")}لافتة جديدة</button>`);
    $("#bnNew").onclick = () => bannerEditor(null);
    $("#bnPrice").onclick = pricingEditor;
    const list = D(await api("admin/banners")).banners || [];
    const filter = args.aud || "all";
    const shown = list.filter((b) => filter === "all" || (b.audience || "personal") === filter);
    c.innerHTML = `${tabs("bnTabs", [["all", `الكل (${list.length})`, "list"], ...AUD.map(([k, l, ic]) => [k, `${l} (${list.filter((b) => (b.audience || "personal") === k).length})`, ic])], filter)}
      <div class="row row-cards">${shown.length ? shown.map((b) => { const v = +b.view_count || 0, k = +b.click_count || 0; return `<div class="col-md-6 col-xl-4"><div class="card">
        <div class="card-body">
          <div class="d-flex justify-content-center mb-3">${bannerPreview(b, true)}</div>
          <div class="d-flex align-items-center gap-2 mb-2"><div class="fw-bold flex-fill text-truncate">${esc(b.title_key || b.text || "لافتة")}</div>${chip(b.audience || "personal")}
            ${b.is_active ? `<span class="badge bg-green-lt">معروضة</span>` : `<span class="badge bg-secondary-lt">موقوفة</span>`}</div>
          <div class="row text-center g-0 border rounded py-2">
            <div class="col"><div class="fw-bold">${fmtNum(v)}</div><div class="small fy-muted">مشاهدة</div></div>
            <div class="col border-start"><div class="fw-bold">${fmtNum(k)}</div><div class="small fy-muted">نقرة</div></div>
            <div class="col border-start"><div class="fw-bold">${v ? fmtNum((k / v) * 100, 1) : 0}%</div><div class="small fy-muted">CTR</div></div>
            <div class="col border-start"><div class="fw-bold">${fmtNum((+b.watch_seconds || 0) / 3600, 1)}</div><div class="small fy-muted">ساعة ظهور</div></div></div>
        </div>
        <div class="card-footer d-flex gap-2"><a class="btn btn-sm flex-fill" href="#/banners/${b.id}">${icon("chart-line", "me-1")}الإحصائيات</a>
          <button class="btn btn-sm flex-fill" data-edit="${b.id}">${icon("edit", "me-1")}تعديل</button>
          <button class="btn btn-sm btn-outline-danger" data-del="${b.id}" title="حذف">${icon("trash")}</button></div></div></div>`; }).join("")
        : `<div class="col-12">${card("", empty("لا توجد لافتات هنا — أنشئ لافتة جديدة", "photo-plus"))}</div>`}</div>`;
    onTabs("bnTabs", (t) => go("banners", t === "all" ? null : { aud: t }));
    $$("[data-edit]").forEach((b) => (b.onclick = () => bannerEditor(list.find((x) => x.id === b.dataset.edit))));
    $$("[data-del]").forEach((b) => (b.onclick = async () => {
      if (!(await confirmBox("حذف اللافتة", "ستختفي اللافتة من التطبيق فوراً.", { danger: true, ok: "حذف" }))) return;
      try { await api(`admin/banners/${b.dataset.del}`, { method: "DELETE" }); toast("تم الحذف"); render(); } catch (e) { toast(e.message, true); }
    }));
  },
};

function bannerPreview(b, small) {
  const media = b.__local || b.image_url || b.media_url || "";
  const isVid = /\.(mp4|webm|mov)(\?|$)/i.test(media) || (b.__localType || "").startsWith("video");
  const fit = (b.media_fit || "cover").toLowerCase();
  const box = (b.media_w != null && b.media_h != null)
    ? `left:${+b.media_x || 0}%;top:${+b.media_y || 0}%;width:${+b.media_w}%;height:${+b.media_h}%;` : "left:0;top:0;width:100%;height:100%;";
  const src = media && !media.startsWith("blob:") ? fileUrl(media) : media;
  const m = media && !/\.(mp3|m4a|ogg|wav)(\?|$)/i.test(media)
    ? (isVid ? `<video src="${esc(src)}" muted autoplay loop playsinline style="position:absolute;${box}object-fit:${fit === "fill" ? "fill" : fit}"></video>`
      : `<img src="${esc(src)}" alt="" style="position:absolute;${box}object-fit:${fit === "fill" ? "fill" : fit}">`) : "";
  return `<div class="${small ? "bn-thumb" : "bn-phone"}" style="${small ? "width:100%;max-width:340px;" : ""}background:linear-gradient(135deg, ${esc(b.color_start || "#A01530")}, ${esc(b.color_end || "#FFD700")})">
    ${m}${b.text ? `<div class="bn-text" style="${small ? "font-size:.85rem" : ""}">${esc(b.text)}</div>` : ""}</div>`;
}

function bannerEditor(b) {
  const isNew = !b;
  const st = Object.assign({ title_key: "", text: "", click_url: "", color_start: "#A01530", color_end: "#FFD700", audience: "personal", is_active: true,
    carousel_seconds: 4, duration_days: 0, media_fit: "cover", media_x: 0, media_y: 0, media_w: 100, media_h: 100 }, b || {});
  let pending = null;
  const m = modal({ size: "xl", title: isNew ? "لافتة جديدة" : "تعديل اللافتة", body: `
    <div class="row g-4"><div class="col-lg-7">
      <label class="form-label">أين تظهر اللافتة؟</label>
      <div class="form-selectgroup form-selectgroup-boxes d-flex mb-3">${AUD.map(([k, l, ic]) => `<label class="form-selectgroup-item flex-fill"><input type="radio" name="bnAud" value="${k}" class="form-selectgroup-input" ${st.audience === k ? "checked" : ""}>
        <span class="form-selectgroup-label d-flex align-items-center gap-2 p-3">${icon(ic, "fs-2")}<span>${l}</span></span></label>`).join("")}</div>
      <div class="row g-2">
        <div class="col-md-6"><label class="form-label">اسم اللافتة (للإدارة)</label><input class="form-control" id="bTitle" value="${esc(st.title_key || "")}" placeholder="مثال: عرض متجر الشفاء"></div>
        <div class="col-md-6"><label class="form-label">رابط عند الضغط</label><input class="form-control ltr" id="bUrl" value="${esc(st.click_url || "")}" placeholder="https://…"></div>
        <div class="col-12"><label class="form-label">النص الظاهر على اللافتة</label><input class="form-control" id="bText" value="${esc(st.text || "")}"></div>
        <div class="col-12"><label class="form-label">الصورة أو الفيديو</label><input class="form-control" type="file" id="bFile" accept="image/*,video/mp4,video/webm">
          <div class="form-hint">الأفضل بنسبة 2.25 : 1 (مثال 1080×480). الفيديو بدون صوت ويتكرر.</div></div>
        <div class="col-md-4"><label class="form-label">طريقة العرض</label><select class="form-select" id="bFit">${[["cover", "ملء اللافتة"], ["contain", "إظهار كامل"], ["fill", "تمديد"]].map(([k, l]) => `<option value="${k}" ${st.media_fit === k ? "selected" : ""}>${l}</option>`).join("")}</select></div>
        <div class="col-md-4"><label class="form-label">لون البداية</label><input type="color" class="form-control form-control-color w-100" id="bC1" value="${esc(st.color_start)}"></div>
        <div class="col-md-4"><label class="form-label">لون النهاية</label><input type="color" class="form-control form-control-color w-100" id="bC2" value="${esc(st.color_end)}"></div>
        <div class="col-md-3"><label class="form-label">أفقي %</label><input type="range" class="form-range" min="-50" max="100" id="bX" value="${+st.media_x || 0}"></div>
        <div class="col-md-3"><label class="form-label">عمودي %</label><input type="range" class="form-range" min="-50" max="100" id="bY" value="${+st.media_y || 0}"></div>
        <div class="col-md-3"><label class="form-label">العرض %</label><input type="range" class="form-range" min="10" max="200" id="bW" value="${+st.media_w || 100}"></div>
        <div class="col-md-3"><label class="form-label">الارتفاع %</label><input type="range" class="form-range" min="10" max="200" id="bH" value="${+st.media_h || 100}"></div>
        <div class="col-md-4"><label class="form-label">مدة الظهور في التقليب (ثانية)</label><input class="form-control" type="number" min="2" id="bSec" value="${st.carousel_seconds || 4}"></div>
        <div class="col-md-4"><label class="form-label">تبدأ في</label><input class="form-control" type="date" id="bStart" value="${esc((st.start_date || "").slice(0, 10))}"></div>
        <div class="col-md-4"><label class="form-label">تنتهي في</label><input class="form-control" type="date" id="bEnd" value="${esc((st.end_date || "").slice(0, 10))}"></div>
        <div class="col-12 mt-2">${sw("bActive", st.is_active !== false, "معروضة الآن")}</div>
      </div></div>
      <div class="col-lg-5"><div class="position-sticky" style="top:0"><label class="form-label">المعاينة كما تظهر في التطبيق</label>
        <div class="p-3 rounded bg-secondary-lt d-flex justify-content-center" id="bPrev"></div>
        <button class="btn btn-sm mt-2" id="bReset">${icon("arrows-maximize", "me-1")}إعادة الضبط على كامل اللافتة</button></div></div></div>`,
    footer: `<button class="btn" data-close>إلغاء</button><button class="btn btn-primary" id="bSave">${icon("device-floppy", "me-1")}حفظ ونشر</button>` });
  const read = () => {
    st.audience = (m.el.querySelector('input[name="bnAud"]:checked') || {}).value || "personal";
    st.title_key = m.$("#bTitle").value; st.text = m.$("#bText").value; st.click_url = m.$("#bUrl").value.trim();
    st.color_start = m.$("#bC1").value; st.color_end = m.$("#bC2").value; st.media_fit = m.$("#bFit").value;
    st.media_x = +m.$("#bX").value; st.media_y = +m.$("#bY").value; st.media_w = +m.$("#bW").value; st.media_h = +m.$("#bH").value;
  };
  const paint = () => { read(); m.$("#bPrev").innerHTML = bannerPreview(st, false); };
  m.el.querySelectorAll("input,select").forEach((i) => i.addEventListener("input", paint));
  m.$("#bReset").onclick = () => { m.$("#bX").value = 0; m.$("#bY").value = 0; m.$("#bW").value = 100; m.$("#bH").value = 100; paint(); };
  m.$("#bFile").onchange = () => { const f = m.$("#bFile").files[0]; if (!f) return; pending = f; st.__local = URL.createObjectURL(f); st.__localType = f.type; paint(); };
  paint();
  m.$("#bSave").onclick = (e) => withBtn(e.currentTarget, async () => {
    read();
    const body = { title_key: st.title_key, text: st.text, click_url: st.click_url, color_start: st.color_start, color_end: st.color_end, audience: st.audience,
      media_fit: st.media_fit, media_x: st.media_x, media_y: st.media_y, media_w: st.media_w, media_h: st.media_h,
      carousel_seconds: Math.max(2, parseInt(m.$("#bSec").value, 10) || 4), start_date: m.$("#bStart").value || null, end_date: m.$("#bEnd").value || null,
      is_active: m.$("#bActive").checked };
    try {
      let id = b && b.id;
      if (id) await api(`admin/banners/${id}`, { method: "PUT", body });
      else id = D(await api("admin/banners", { method: "POST", body })).id;
      if (pending && id) {
        const isImg = pending.type.startsWith("image/");
        const fd = new FormData(); fd.append(isImg ? "image" : "media", pending);
        const up = D(await api(`admin/banners/${id}/${isImg ? "upload-image" : "upload-media"}`, { method: "POST", form: fd, timeout: 120000 }));
        const nb = up.banner || up; const url = nb.image_url || nb.media_url;
        if (url) await api(`admin/banners/${id}`, { method: "PUT", body: { [isImg ? "image_url" : "media_url"]: url } }).catch(() => {});
      }
      toast(isNew ? "تم نشر اللافتة" : "تم حفظ اللافتة"); m.close(); render();
    } catch (err) { toast(err.message, true); }
  });
}

async function pricingEditor() {
  const p = D(await api("admin/banners-pricing"));
  const m = modal({ title: "أسعار إيجار مساحة اللافتات", body: `
    <p class="fy-muted">تُحسب التكلفة المقترحة لكل لافتة من إحصائياتها الفعلية بثلاث طرق، وتختار منها عند الاتفاق مع التاجر أو المستثمر.</p>
    <div class="row g-2"><div class="col-4"><label class="form-label">العملة</label><input class="form-control" id="prCur" value="${esc(p.currency)}"></div>
      <div class="col-4"><label class="form-label">لكل 1000 مشاهدة (CPM)</label><input class="form-control" id="prCpm" type="number" step="0.01" value="${p.cpm}"></div>
      <div class="col-4"><label class="form-label">لكل نقرة (CPC)</label><input class="form-control" id="prCpc" type="number" step="0.01" value="${p.cpc}"></div>
      <div class="col-4"><label class="form-label">إيجار يومي ثابت</label><input class="form-control" id="prDay" type="number" step="0.01" value="${p.per_day}"></div>
      <div class="col-4"><label class="form-label">مُعامل جمهور الأعمال</label><input class="form-control" id="prBiz" type="number" step="0.05" value="${p.business_factor}"></div>
      <div class="col-4"><label class="form-label">مُعامل القسمين</label><input class="form-control" id="prBoth" type="number" step="0.05" value="${p.both_factor}"></div></div>
    <div class="form-hint mt-2">المُعامل يرفع أو يخفض السعر حسب الجمهور (مثال 1.5 = أغلى بـ 50% لجمهور التجار).</div>`,
    footer: `<button class="btn" data-close>إلغاء</button><button class="btn btn-primary" id="prSave">حفظ</button>` });
  m.$("#prSave").onclick = (e) => withBtn(e.currentTarget, async () => {
    const n = (id) => parseFloat(m.$(id).value) || 0;
    try { await api("admin/banners-pricing", { method: "PUT", body: { currency: m.$("#prCur").value || "USD", cpm: n("#prCpm"), cpc: n("#prCpc"), per_day: n("#prDay"), business_factor: n("#prBiz") || 1, both_factor: n("#prBoth") || 1 } }); toast("تم حفظ الأسعار"); m.close(); if (App.sub && App.sub[0]) render(); } catch (err) { toast(err.message, true); }
  });
}

async function bannerInsights(c, id, days) {
  const d = D(await api(`admin/banners/${id}/insights?days=${days}`));
  $("#pageTitle").textContent = d.banner.title || "إحصائيات اللافتة";
  $("#pagePre").innerHTML = `<a href="#/banners">اللافتات</a> / الإحصائيات ${chip(d.banner.audience)}`;
  setActions(`<div class="btn-group">${[7, 30, 90, 365].map((n) => `<a class="btn ${n === days ? "btn-primary" : ""}" href="#/banners/${id}?days=${n}">${n === 365 ? "سنة" : n + " يوم"}</a>`).join("")}</div>
    <button class="btn" id="bnPrice2">${icon("coin", "me-1")}الأسعار</button>`);
  $("#bnPrice2").onclick = pricingEditor;
  const t = d.totals, e = d.estimate;
  c.innerHTML = `<div class="row row-cards">
      <div class="col-sm-6 col-lg-3">${kpi("المشاهدات", fmtNum(t.views), "eye", "primary", `متوسط ${fmtNum(t.avg_daily_views, 1)} يومياً`)}</div>
      <div class="col-sm-6 col-lg-3">${kpi("النقرات", fmtNum(t.clicks), "click", "azure", `CTR ${fmtNum(t.ctr, 2)}%`)}</div>
      <div class="col-sm-6 col-lg-3">${kpi("وقت الظهور", fmtNum(t.watch_seconds / 3600, 1) + " ساعة", "clock", "green", `${t.active_days} يوم نشط`)}</div>
      <div class="col-sm-6 col-lg-3">${kpi("منذ الإنشاء", fmtNum(t.lifetime_views), "history", "yellow", `${fmtNum(t.lifetime_clicks)} نقرة`)}</div></div>
    <div class="row row-cards mt-1">
      <div class="col-lg-8">${card("المشاهدات والنقرات يومياً", `<div id="biDaily" style="min-height:300px"></div>`)}</div>
      <div class="col-lg-4">${card("حسب القسم والنظام", `<div id="biSec" style="min-height:180px"></div><div id="biPlat" style="min-height:160px"></div>`)}</div></div>
    <div class="mt-3">${card(`التكلفة المقترحة للفترة (${days} يوم) — ${esc(e.currency)}`, `<div class="row text-center">
        <div class="col-md-4"><div class="fy-muted">حسب المشاهدات (CPM ${fmtNum(d.pricing.cpm, 2)})</div><div class="display-6 fw-bold text-primary">${fmtNum(e.by_views, 2)}</div></div>
        <div class="col-md-4 border-start"><div class="fy-muted">حسب النقرات (CPC ${fmtNum(d.pricing.cpc, 2)})</div><div class="display-6 fw-bold text-primary">${fmtNum(e.by_clicks, 2)}</div></div>
        <div class="col-md-4 border-start"><div class="fy-muted">إيجار يومي (${fmtNum(d.pricing.per_day, 2)}/يوم)</div><div class="display-6 fw-bold text-primary">${fmtNum(e.by_days, 2)}</div></div></div>
      <div class="small fy-muted mt-2">مُعامل الجمهور المطبّق: ${e.factor}. الإحصائيات مجمّعة يومياً بلا أي بيانات شخصية عن العملاء.</div>`)}</div>`;
  const s = d.series || [];
  chart($("#biDaily"), { chart: { type: "area", height: 300, stacked: false }, stroke: { curve: "smooth", width: 2 }, fill: { type: "gradient", gradient: { opacityFrom: .3, opacityTo: .02 } },
    series: [{ name: "مشاهدات", data: s.map((x) => x.views) }, { name: "نقرات", data: s.map((x) => x.clicks) }],
    xaxis: { categories: s.map((x) => x.day.slice(5)), labels: { hideOverlappingLabels: true } } });
  chart($("#biSec"), { chart: { type: "donut", height: 180 }, labels: ["الشخصي", "الأعمال"], colors: ["#1E6FD9", "#A01530"],
    series: [d.by_section.personal?.views || 0, d.by_section.business?.views || 0] });
  const pl = Object.entries(d.by_platform || {});
  chart($("#biPlat"), { chart: { type: "bar", height: 160 }, plotOptions: { bar: { horizontal: true, borderRadius: 4 } }, series: [{ name: "مشاهدات", data: pl.map(([, v]) => v) }], xaxis: { categories: pl.map(([k]) => k) } });
}
