/* Suggestions & support: conversations list + chat with text, image, video
   and voice replies, ticket status. */
"use strict";
const SUG_ST = { pending: ["قيد المراجعة", "yellow"], proposed: ["مقترح", "blue"], in_progress: ["قيد التنفيذ", "azure"], completed: ["تم تنفيذه", "green"], rejected: ["مرفوض", "red"] };
const sugBadge = (s) => { const [t, c] = SUG_ST[s] || [s || "—", "secondary"]; return `<span class="badge bg-${c}-lt">${esc(t)}</span>`; };
let supTimers = [];
let supState = { filter: "", q: "", uid: null, name: "", ticket: null, attach: null, rec: null };
function stopSup() { supTimers.forEach(clearInterval); supTimers = []; if (supState.rec) { try { supState.rec.stop(); } catch (_) {} supState.rec = null; } }
window.addEventListener("hashchange", stopSup);

Pages.support = {
  title: "الاقتراحات والدعم", pre: "محادثات العملاء من القسمين",
  async render(c, args, sub) {
    stopSup();
    supState.uid = sub && sub[0] ? sub[0] : null;
    c.innerHTML = `<div class="card"><div class="row g-0">
      <div class="col-lg-4 border-end"><div class="card-header flex-column align-items-stretch gap-2">
          <div class="input-icon"><span class="input-icon-addon">${icon("search")}</span><input class="form-control" id="supQ" placeholder="بحث بالاسم" value="${esc(supState.q)}"></div>
          <select class="form-select" id="supF"><option value="">كل الحالات</option>${Object.entries(SUG_ST).map(([k, [t]]) => `<option value="${k}" ${supState.filter === k ? "selected" : ""}>${t}</option>`).join("")}</select></div>
        <div class="list-group list-group-flush overflow-auto" style="max-height:calc(100vh - 300px)" id="supList">${loading()}</div></div>
      <div class="col-lg-8"><div class="chat-wrap" id="supChat">${empty("اختر محادثة من القائمة", "messages")}</div></div></div></div>`;
    $("#supQ").onkeydown = (e) => { if (e.key === "Enter") { supState.q = e.target.value.trim(); loadConvs(); } };
    $("#supF").onchange = (e) => { supState.filter = e.target.value; loadConvs(); };
    await loadConvs();
    if (supState.uid) openConv(supState.uid);
    supTimers.push(setInterval(() => loadConvs(true), 8000));
    supTimers.push(setInterval(() => supState.uid && openConv(supState.uid, true), 4000));
  },
};

async function loadConvs(silent) {
  const box = $("#supList"); if (!box) return;
  try {
    const q = new URLSearchParams({ per_page: "60" }); if (supState.q) q.set("search", supState.q); if (supState.filter) q.set("status", supState.filter);
    const d = D(await api(`suggestions/conversations?${q}`));
    const rows = d.items || d.conversations || [];
    let unread = 0;
    box.innerHTML = rows.map((u) => { const uid = u.user_id || u.sender_id || u.id; const n = u.user_name || u.name || "عميل"; unread += +u.unread_count || 0;
      return `<a href="#/support/${uid}" class="list-group-item list-group-item-action d-flex gap-2 ${uid === supState.uid ? "active" : ""}" data-name="${esc(n)}">
        <span class="avatar bg-primary-lt">${esc(n.charAt(0))}</span><div class="flex-fill min-w-0"><div class="d-flex justify-content-between"><b class="text-truncate">${esc(n)}</b><span class="small fy-muted text-nowrap">${fmtAgo(u.last_message_at)}</span></div>
        <div class="d-flex justify-content-between gap-1"><span class="small fy-muted text-truncate">${esc(u.last_is_from_admin ? "أنت: " : "")}${esc(u.last_message || "")}</span>
        ${u.unread_count > 0 ? `<span class="badge bg-red text-white">${u.unread_count}</span>` : ""}</div><div class="mt-1">${sugBadge(u.last_status || "pending")}</div></div></a>`; }).join("") || `<div class="p-3">${empty("لا توجد محادثات", "message-off")}</div>`;
    setBadge("support", unread);
  } catch (e) { if (!silent) box.innerHTML = `<div class="p-3">${errorBox(e)}</div>`; }
}

function bubble(m) {
  const me = m.is_from_admin || m.role === "admin" || m.sender === "admin";
  const media = [...(m.images || []).map((u) => `<a href="${fileUrl(u)}" target="_blank"><img src="${fileUrl(u)}" loading="lazy" class="mb-1"></a>`),
    ...(m.videos || []).map((u) => `<video src="${fileUrl(u)}" controls class="mb-1"></video>`),
    ...(m.audios || []).map((u) => `<audio src="${fileUrl(u)}" controls style="max-width:240px"></audio>`)].join("");
  return `<div class="bubble ${me ? "me" : "them"}">${media}${m.body ? esc(m.body) : ""}<div class="meta">${fmtTime(m.created_at)}${m.is_edited ? " · مُعدّلة" : ""}</div></div>`;
}

async function openConv(uid, silent) {
  const box = $("#supChat"); if (!box) return;
  try {
    if (!silent) api(`suggestions/conversations/${uid}/read`, { method: "POST" }).catch(() => {});
    const d = D(await api(`suggestions/conversations/${uid}/messages`));
    const all = (d.items || d.messages || []).slice().sort((a, b) => (toDate(a.created_at) || 0) - (toDate(b.created_at) || 0));
    const tids = [...new Set(all.map((m) => m.suggestion_id).filter(Boolean))];
    if (!tids.includes(supState.ticket)) supState.ticket = tids[tids.length - 1] || null;
    const shown = supState.ticket ? all.filter((m) => m.suggestion_id === supState.ticket) : all;
    const head = all.find((m) => m.kind === "suggestion" && m.suggestion_id === supState.ticket);
    const name = (document.querySelector(`#supList a[href="#/support/${uid}"]`) || {}).dataset?.name || d.user_name || "عميل";
    const body = $("#supBody");
    const atBottom = body ? body.scrollHeight - body.scrollTop - body.clientHeight < 80 : true;
    if (silent && body && body.dataset.n === String(shown.length)) return;
    if (!silent || !body) {
      box.innerHTML = `<div class="card-header d-flex gap-2 align-items-center"><span class="avatar bg-primary text-white">${esc(name.charAt(0))}</span><b class="flex-fill">${esc(name)}</b>
          <a class="btn btn-sm" href="#/customers/${uid}">${icon("user", "me-1")}ملف العميل</a>
          <select class="form-select form-select-sm w-auto" id="supSt">${Object.entries(SUG_ST).map(([k, [t]]) => `<option value="${k}" ${(head?.status || "pending") === k ? "selected" : ""}>${t}</option>`).join("")}</select></div>
        ${tids.length > 1 ? `<div class="px-3 pt-2 d-flex gap-1 flex-wrap">${tids.map((t) => { const s = all.find((m) => m.kind === "suggestion" && m.suggestion_id === t); return `<button class="btn btn-sm ${t === supState.ticket ? "btn-primary" : ""}" data-tk="${t}">${esc(String((s && (s.title || s.body)) || t.slice(0, 8)).slice(0, 22))}</button>`; }).join("")}</div>` : ""}
        <div class="chat-body" id="supBody"></div>
        <div class="card-footer"><div id="supAtt" class="small mb-2 d-none"></div><div class="input-group">
          <button class="btn" id="supFile" title="صورة أو فيديو">${icon("paperclip")}</button><button class="btn" id="supMic" title="رسالة صوتية">${icon("microphone")}</button>
          <input class="form-control" id="supMsg" placeholder="اكتب ردك…"><button class="btn btn-primary" id="supSend">${icon("send")}</button></div>
          <input type="file" id="supPick" class="d-none" accept="image/*,video/*,audio/*"></div>`;
      $$("[data-tk]").forEach((b) => (b.onclick = () => { supState.ticket = b.dataset.tk; openConv(uid); }));
      $("#supSt").onchange = async (e) => { if (!supState.ticket) return; try { await api(`suggestions/${supState.ticket}`, { method: "PATCH", body: { status: e.target.value } }); toast("تم تحديث الحالة وأُبلغ العميل"); loadConvs(true); } catch (err) { toast(err.message, true); } };
      $("#supFile").onclick = () => $("#supPick").click();
      $("#supPick").onchange = () => { const f = $("#supPick").files[0]; if (f) setAttach(f); };
      $("#supMic").onclick = toggleRec;
      $("#supMsg").onkeydown = (e) => { if (e.key === "Enter") sendSup(uid); };
      $("#supSend").onclick = () => sendSup(uid);
    }
    const b2 = $("#supBody");
    b2.innerHTML = shown.length ? shown.map(bubble).join("") : empty("لا توجد رسائل بعد", "message");
    b2.dataset.n = String(shown.length);
    if (!silent || atBottom) b2.scrollTop = b2.scrollHeight;
  } catch (e) { if (!silent) box.innerHTML = errorBox(e); }
}

function setAttach(f) {
  supState.attach = f;
  const el = $("#supAtt"); el.classList.remove("d-none");
  el.innerHTML = `${icon("paperclip")} ${esc(f.name || "مرفق")} <a href="#" id="supAttX" class="text-danger ms-2">إزالة</a>`;
  $("#supAttX").onclick = (e) => { e.preventDefault(); supState.attach = null; el.classList.add("d-none"); };
}

async function toggleRec() {
  if (supState.rec) { supState.rec.stop(); return; }
  try {
    const stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    const mime = ["audio/webm;codecs=opus", "audio/ogg;codecs=opus", "audio/mp4"].find((t) => window.MediaRecorder && MediaRecorder.isTypeSupported(t)) || "";
    const rec = new MediaRecorder(stream, mime ? { mimeType: mime } : undefined); const parts = [];
    rec.ondataavailable = (e) => e.data.size && parts.push(e.data);
    rec.onstop = () => { stream.getTracks().forEach((t) => t.stop()); supState.rec = null; $("#supMic").classList.remove("btn-danger");
      const type = rec.mimeType || "audio/webm"; const ext = type.includes("mp4") ? "m4a" : type.includes("ogg") ? "ogg" : "webm";
      setAttach(new File(parts, `voice-${Date.now()}.${ext}`, { type })); };
    rec.start(); supState.rec = rec; $("#supMic").classList.add("btn-danger"); toast("جاري التسجيل… اضغط الميكروفون للإيقاف");
  } catch (_) { toast("لا يمكن الوصول للميكروفون", true); }
}

async function sendSup(uid) {
  const msg = $("#supMsg").value.trim(); const f = supState.attach;
  if (!msg && !f) return;
  const btn = $("#supSend");
  await withBtn(btn, async () => {
    try {
      if (f) {
        const fd = new FormData(); if (msg) fd.append("body", msg); if (supState.ticket) fd.append("suggestion_id", supState.ticket);
        const kind = f.type.startsWith("image/") ? "images" : f.type.startsWith("video/") ? "videos" : "audios";
        fd.append(kind, f, f.name || "file");
        await api(`suggestions/conversations/${uid}/reply-media`, { method: "POST", form: fd, timeout: 120000 });
        supState.attach = null; $("#supAtt").classList.add("d-none");
      } else if (supState.ticket) await api(`suggestions/${supState.ticket}/reply`, { method: "POST", body: { body: msg } });
      else await api(`suggestions/conversations/${uid}/reply`, { method: "POST", body: { body: msg } });
      $("#supMsg").value = ""; await openConv(uid); loadConvs(true);
    } catch (e) { toast(e.message, true); }
  });
}
