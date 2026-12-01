/* Notifications: (1) the admin's own activity feed (bell + page), grouped and
   timed; (2) broadcasts to customers — everyone, one section, or admins. */
"use strict";
const FEED_GROUPS = [["all", "الكل", "list"], ["subs", "الاشتراكات", "receipt"], ["otp", "التحقق", "shield-check"], ["support", "الدعم", "messages"], ["users", "عملاء جدد", "user-plus"], ["banks", "البنوك", "building-bank"]];
const FEED_STYLE = { subs: ["yellow", "receipt"], otp: ["red", "shield-x"], support: ["azure", "message-dots"], users: ["green", "user-plus"], banks: ["purple", "building-bank"] };
let feedCache = [];
let feedFilter = "all";

async function loadFeed() {
  const feed = [];
  const tasks = [
    api("admin/subscription-requests?status=pending").then(D).then((d) => {
      const rows = d.requests || d || []; setBadge("subs", rows.length);
      rows.slice(0, 15).forEach((r) => feed.push({ g: "subs", hot: true, title: `طلب اشتراك ${planAr(r.plan_name)}`, desc: `${r.user_name || "—"}${r.amount ? " · " + fmtMoney(r.amount, r.currency) : ""}`, at: r.created_at, href: `#/subscriptions?open=${r.id}` }));
    }),
    api("admin/otp/recent?only=failed&limit=20").then(D).then((d) => {
      const rows = d.requests || []; const hour = Date.now() - 3600e3;
      setBadge("otp", rows.filter((r) => r.live).length);
      rows.forEach((r) => feed.push({ g: "otp", hot: r.live, title: r.live ? "كود تحقق لم يصل — ما زال سارياً" : "كود تحقق لم يصل", desc: `${r.customer ? r.customer.name : "تسجيل جديد"} · ${r.phone || ""} · ${r.purpose_ar}`, at: r.created_at, href: r.user_id ? `#/customers/${r.user_id}?tab=otp` : "#/otp", recent: toDate(r.created_at) > hour }));
    }),
    api("suggestions/conversations?per_page=10").then(D).then((d) => {
      const rows = d.items || d.conversations || []; let unread = 0;
      rows.forEach((x) => { const u = +x.unread_count || +x.unread || 0; unread += u; feed.push({ g: "support", hot: u > 0, title: `رسالة دعم — ${x.user_name || x.name || "عميل"}`, desc: x.last_message || "", at: x.last_message_at || x.updated_at, href: `#/support/${x.user_id || x.id}` }); });
      setBadge("support", unread);
    }),
    api("admin/customers/search?per_page=8").then(D).then((d) => (d.customers || []).forEach((u) => feed.push({ g: "users", title: `عميل جديد — ${u.full_name || "—"}`, desc: `${u.phone || u.email || ""}`, at: u.created_at, href: `#/customers/${u.id}` }))),
    api("admin/accounting/operations?limit=6").then(D).then((d) => (d.operations || d.items || d || []).forEach((x) => feed.push({ g: "banks", title: `${x.type === "withdraw" ? "صرفية" : "إيداع"} — ${x.bank_name || ""}`, desc: `${fmtMoney(x.amount, x.currency)} ${x.description ? "· " + x.description : ""}`, at: x.created_at, href: "#/accounting" }))),
  ];
  await Promise.allSettled(tasks);
  feed.sort((a, b) => (toDate(b.at) || 0) - (toDate(a.at) || 0));
  feedCache = feed;
  const hot = feed.filter((n) => n.hot).length;
  const bc = $("#bellCount"); if (bc) { bc.textContent = hot > 99 ? "99+" : hot; bc.classList.toggle("d-none", !hot); }
  return feed;
}

function feedItem(n) {
  const [c, ic] = FEED_STYLE[n.g] || ["secondary", "bell"];
  return `<a href="${n.href || "#"}" class="list-group-item list-group-item-action d-flex gap-3 align-items-start ${n.hot ? `bg-${c}-lt` : ""}">
    <span class="avatar avatar-sm bg-${c}-lt text-${c}">${icon(ic)}</span>
    <div class="flex-fill min-w-0"><div class="fw-bold text-truncate">${esc(n.title)}</div><div class="small fy-muted text-truncate">${esc(n.desc || "")}</div></div>
    <div class="text-end small text-nowrap"><div>${fmtTime(n.at)}</div><div class="fy-muted">${fmtDate(n.at)}</div></div></a>`;
}

const Bell = {
  open: false,
  async toggle(e) {
    e && e.preventDefault();
    const menu = $("#bellMenu"); this.open = !this.open; menu.classList.toggle("show", this.open);
    if (!this.open) return;
    menu.innerHTML = `<div class="card"><div class="card-header"><h3 class="card-title">الإشعارات</h3><div class="card-actions"><a href="#/notifications" class="small">عرض الكل</a></div></div><div class="list-group list-group-flush">${loading()}</div></div>`;
    const feed = await loadFeed();
    menu.querySelector(".list-group").innerHTML = feed.slice(0, 12).map(feedItem).join("") || empty("لا توجد إشعارات", "bell-off");
    menu.querySelectorAll("a").forEach((a) => a.addEventListener("click", () => { this.open = false; menu.classList.remove("show"); }));
  },
};

Pages.notifications = {
  title: "الإشعارات", pre: "نشاط اللوحة وإرسال الإشعارات للعملاء",
  async render(c, args) {
    const tab = args.tab || "feed";
    c.innerHTML = `${tabs("ntTabs", [["feed", "نشاط اللوحة", "bell"], ["send", "إرسال إشعار للعملاء", "send"], ["history", "الإشعارات المرسلة", "history"]], tab)}<div id="ntBody"></div>`;
    onTabs("ntTabs", (t) => go("notifications", { tab: t }));
    const b = $("#ntBody");
    if (tab === "feed") {
      b.innerHTML = `<div class="card"><div class="card-header">${tabs("fdTabs", FEED_GROUPS, feedFilter).replace("mb-3", "card-header-tabs")}</div><div class="list-group list-group-flush" id="fdList">${loading()}</div></div>`;
      const paint = () => { const rows = feedCache.filter((n) => feedFilter === "all" || n.g === feedFilter); $("#fdList").innerHTML = rows.map(feedItem).join("") || `<div class="card-body">${empty("لا توجد إشعارات في هذا القسم", "bell-off")}</div>`; };
      onTabs("fdTabs", (t) => { feedFilter = t; paint(); });
      await loadFeed(); paint();
    } else if (tab === "send") {
      b.innerHTML = `<div class="row row-cards"><div class="col-lg-7">${card("رسالة جديدة", `
        <label class="form-label">إلى من؟</label>
        <div class="form-selectgroup form-selectgroup-pills mb-3">${[["all", "كل العملاء", "users"], ["personal", "عملاء القسم الشخصي", "user"], ["business", "عملاء قسم الأعمال", "building-store"], ["admins", "المدراء فقط", "user-shield"]].map(([k, l, ic], i) => `<label class="form-selectgroup-item"><input type="radio" name="ntTarget" value="${k}" class="form-selectgroup-input" ${i === 0 ? "checked" : ""}><span class="form-selectgroup-label">${icon(ic, "me-1")}${l}</span></label>`).join("")}</div>
        <div class="row g-2"><div class="col-md-8"><label class="form-label">العنوان</label><input class="form-control" id="ntTitle" maxlength="80"></div>
          <div class="col-md-4"><label class="form-label">النوع</label><select class="form-select" id="ntType"><option value="info">معلومة</option><option value="success">خبر سار</option><option value="warning">تنبيه</option></select></div>
          <div class="col-12"><label class="form-label">الرسالة</label><textarea class="form-control" id="ntMsg" rows="4" maxlength="500"></textarea></div></div>
        <button class="btn btn-primary mt-3" id="ntSend">${icon("send", "me-1")}إرسال الآن</button>`)}</div>
        <div class="col-lg-5">${card("المعاينة على الجوال", `<div class="p-3 rounded" style="background:#111;color:#fff"><div class="d-flex gap-2 align-items-start p-2 rounded" style="background:rgba(255,255,255,.08)">
          <img src="assets/logo.png" style="width:34px;height:34px;border-radius:8px"><div class="flex-fill"><div class="d-flex justify-content-between small"><b>FYONA</b><span class="opacity-75">الآن</span></div>
          <div class="fw-bold" id="pvT">العنوان</div><div class="small opacity-75" id="pvM">نص الرسالة يظهر هنا</div></div></div></div>`)}</div></div>`;
      const pv = () => { $("#pvT").textContent = $("#ntTitle").value || "العنوان"; $("#pvM").textContent = $("#ntMsg").value || "نص الرسالة يظهر هنا"; };
      $("#ntTitle").oninput = pv; $("#ntMsg").oninput = pv;
      $("#ntSend").onclick = (e) => withBtn(e.currentTarget, async () => {
        const target = $('input[name="ntTarget"]:checked').value; const title = $("#ntTitle").value.trim(); const message = $("#ntMsg").value.trim();
        if (!title || !message) return toast("اكتب العنوان والرسالة", true);
        const who = { all: "كل العملاء", personal: "عملاء القسم الشخصي", business: "عملاء قسم الأعمال", admins: "المدراء" }[target];
        if (!(await confirmBox("إرسال الإشعار", `سيصل الإشعار إلى ${who} داخل التطبيق وعلى أجهزتهم.`, { ok: "إرسال" }))) return;
        try { await api("admin/notifications", { method: "POST", body: { title, message, type: $("#ntType").value, target } }); toast(`أُرسل إلى ${who}`); go("notifications", { tab: "history" }); } catch (err) { toast(err.message, true); }
      });
    } else {
      const d = D(await api("admin/notifications"));
      const rows = d.notifications || [];
      b.innerHTML = card(`المرسلة (${rows.length})`, rows.length ? `<div class="list-group list-group-flush">${rows.map((n) => `<div class="list-group-item"><div class="d-flex gap-2 align-items-center">
          <span class="badge bg-${n.type === "warning" ? "orange" : n.type === "success" ? "green" : "blue"}-lt">${{ warning: "تنبيه", success: "خبر سار" }[n.type] || "معلومة"}</span>
          <b class="flex-fill">${esc(n.title)}</b>${{ all: chip("both", "الكل"), personal: chip("personal"), business: chip("business"), admins: `<span class="badge bg-dark-lt">المدراء</span>`, users: chip("both", "العملاء") }[n.target] || ""}
          <span class="small fy-muted text-nowrap">${fmtDT(n.sent_at || n.created_at)}</span></div>
          <div class="fy-muted mt-1">${esc(n.message)}</div><div class="small fy-muted mt-1">${icon("eye")} قرأه ${fmtNum(n.read_count)}</div></div>`).join("")}</div>` : empty("لم تُرسل إشعارات بعد", "send-off"));
    }
  },
};
