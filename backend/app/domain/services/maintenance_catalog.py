"""Maintenance catalog: every button and inner feature the admin can stop.

One source of truth for the admin panel (tree with Arabic/English labels),
for `normalize_disabled_buttons` (allowed keys) and for the maintenance
notifications (labels). Keys follow the app routes, so the app's router
guard matches them without a per-key table: `business/sales/add` is the
route `/sales/add` of the Business section; a parent key stops its whole
subtree (`business/sales` also stops `business/sales/add`).
"""
from __future__ import annotations

# (key, ar, en, [(sub_key, ar, en), ...])
_PERSONAL = [
    ("personal/transactions", "المعاملات", "Transactions", [
        ("personal/transactions/add-income", "إضافة دخل", "Add income"),
        ("personal/transactions/add-expense", "إضافة مصروف", "Add expense"),
    ]),
    ("personal/banks", "البنوك", "Banks", []),
    ("personal/debts", "الديون", "Debts", []),
    ("personal/budget", "الميزانية", "Budget", []),
    ("personal/savings", "الأهداف", "Goals", []),
    ("personal/ai", "سارة", "Sara", []),
    ("personal/suggestions", "الاقتراحات والتطوير", "Suggestions", []),
]

_BUSINESS = [
    ("business/sales", "فاتورة مبيعات", "Sales invoice", [
        ("business/sales/add", "إنشاء فاتورة بيع", "New sale"),
        ("business/sales/view", "عرض فاتورة بيع", "View sale"),
    ]),
    ("business/purchases", "فاتورة مشتريات", "Purchase invoice", [
        ("business/purchases/add", "إنشاء فاتورة شراء", "New purchase"),
        ("business/purchases/view", "عرض فاتورة شراء", "View purchase"),
    ]),
    ("business/invoices", "الفواتير", "Invoices", [
        ("business/invoices/view", "عرض الفواتير", "View invoices"),
        ("business/invoices/design", "تصميم الفاتورة", "Invoice design"),
    ]),
    ("business/returns", "المرتجعات", "Returns", [
        ("business/returns/add", "إنشاء مرتجع", "New return"),
    ]),
    ("business/customers", "العملاء", "Customers", [
        ("business/customers/detail", "بطاقة العميل", "Customer card"),
    ]),
    ("business/suppliers", "الموردون", "Suppliers", [
        ("business/suppliers/detail", "بطاقة المورد", "Supplier card"),
    ]),
    ("business/inventory", "المخزن", "Warehouse", [
        ("business/inventory/categories", "الأصناف", "Categories"),
        ("business/inventory/settings", "إعدادات المخزن", "Warehouse settings"),
        ("business/inventory/falcon", "الجرد السريع", "Quick count"),
    ]),
    ("business/income-expense", "الدخل والمصروفات", "Income & expenses", []),
    ("business/transactions", "المعاملات", "Transactions", []),
    ("business/banks", "البنوك", "Banks", []),
    ("business/debts", "الديون", "Debts", []),
    ("business/reports", "التقارير", "Reports", [
        ("business/reports/view", "عرض التقرير", "Report view"),
    ]),
    ("business/employees", "الموظفون", "Employees", [
        ("business/employees/add", "إضافة موظف", "Add employee"),
        ("business/employees/salary", "الرواتب", "Salaries"),
        ("business/employees/debts", "سلف الموظفين", "Employee advances"),
    ]),
    ("business/reconciliation", "المطابقة", "Reconciliation", [
        ("business/reconciliation/bank", "مطابقة البنك", "Bank reconciliation"),
        ("business/reconciliation/inventory", "مطابقة المخزن", "Inventory reconciliation"),
    ]),
    ("business/ai", "سارة", "Sara", []),
    ("business/backup", "النسخ الاحتياطي", "Backup", []),
    ("business/data-import", "الاستيراد الذكي", "Smart import", []),
    ("business/branches", "الفروع", "Branches", []),
]

SECTIONS = {
    "personal": ("القسم الشخصي", "Personal section", _PERSONAL),
    "business": ("قسم الأعمال", "Business section", _BUSINESS),
}


def tree() -> list[dict]:
    """Catalog for the admin panel: sections → buttons → inner features."""
    out = []
    for sec, (ar, en, items) in SECTIONS.items():
        out.append({
            "key": sec, "ar": ar, "en": en,
            "buttons": [
                {"key": k, "ar": a, "en": e,
                 "features": [{"key": sk, "ar": sa, "en": se} for sk, sa, se in subs]}
                for k, a, e, subs in items
            ],
        })
    return out


def flat(section: str) -> list[str]:
    """Every stoppable key of a section (buttons first, then features)."""
    items = SECTIONS.get(section, ("", "", []))[2]
    keys = [k for k, _, _, _ in items]
    for _, _, _, subs in items:
        keys += [sk for sk, _, _ in subs]
    return keys


def label(key: str, lang: str = "ar") -> str:
    k = (key or "").strip("/")
    for _sec, (_ar, _en, items) in SECTIONS.items():
        for bk, ba, be, subs in items:
            if bk == k:
                return be if lang == "en" else ba
            for sk, sa, se in subs:
                if sk == k:
                    return (f"{be} — {se}" if lang == "en" else f"{ba} — {sa}")
    return k
