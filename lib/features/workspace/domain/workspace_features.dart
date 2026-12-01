// FYONA Smart Workspace — the business features a merchant can show or hide
// (owner, 01-12). Pure Dart: the rules are unit-tested without Flutter.
//
// Hiding a feature hides every way INTO it (buttons, cards, menus, routes,
// Sara's links). It never deletes, disables or changes data: records,
// balances, reports and accounting stay exactly as they are — the
// transactions log and the reports keep showing everything.
//
// Always shown (cannot be hidden): home, banks & cash, transactions log,
// reports, Sara. Falcon «الصقر» and stock count are part of inventory.

/// A business feature that can be shown or hidden.
enum WorkspaceFeature {
  sales,
  purchases,
  returns,
  inventory,
  debts,
  incomeExpense,
  reconciliation,
  employees,
  branches;

  static WorkspaceFeature? byName(String? name) {
    for (final f in values) {
      if (f.name == name) return f;
    }
    return null;
  }
}

/// Features that are always visible (shown on the customization page as
/// «دائماً ظاهرة»).
const kCoreFeatures = ['home', 'banks', 'transactions', 'reports', 'sara'];

/// What the merchant chose. `features == null` → everything (the default for
/// every account that never customized: nothing changes for them).
class WorkspaceProfile {
  final Set<WorkspaceFeature>? features;
  final String? activity;
  final Map<String, bool> answers;

  /// Last change (ms since epoch): the newest wins between devices.
  final int at;

  const WorkspaceProfile({this.features, this.activity, this.answers = const {}, this.at = 0});

  static const all = WorkspaceProfile();

  bool get showsEverything => features == null || features!.length == WorkspaceFeature.values.length;

  bool has(WorkspaceFeature f) => features == null || features!.contains(f);

  Set<WorkspaceFeature> get enabled => features ?? WorkspaceFeature.values.toSet();

  Set<WorkspaceFeature> get hidden => WorkspaceFeature.values.toSet().difference(enabled);

  WorkspaceProfile copyWith({Set<WorkspaceFeature>? features, bool everything = false, String? activity,
          Map<String, bool>? answers, required int at}) =>
      WorkspaceProfile(
        features: everything ? null : WorkspaceRules.normalize(features ?? enabled),
        activity: activity ?? this.activity,
        answers: answers ?? this.answers,
        at: at,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'features': features == null ? null : [for (final f in features!) f.name],
        if (activity != null) 'activity': activity,
        if (answers.isNotEmpty) 'answers': answers,
        'at': at,
      };

  static WorkspaceProfile fromJson(Object? raw) {
    if (raw is! Map) return all;
    final list = raw['features'];
    return WorkspaceProfile(
      features: list is List
          ? {for (final n in list) ?WorkspaceFeature.byName('$n')}
          : null,
      activity: raw['activity'] as String?,
      answers: {
        for (final e in (raw['answers'] as Map? ?? const {}).entries)
          if (e.value is bool) '${e.key}': e.value as bool,
      },
      at: (raw['at'] as num?)?.toInt() ?? 0,
    );
  }
}

abstract final class WorkspaceRules {
  /// Returns are always «of» sales or purchases: without both, no returns.
  static Set<WorkspaceFeature> normalize(Set<WorkspaceFeature> s) {
    final out = {...s};
    if (!out.contains(WorkspaceFeature.sales) && !out.contains(WorkspaceFeature.purchases)) {
      out.remove(WorkspaceFeature.returns);
    }
    return out;
  }

  /// Turning [f] on or off with its links: returns needs sales; hiding the
  /// last of sales/purchases hides returns too.
  static Set<WorkspaceFeature> toggle(Set<WorkspaceFeature> current, WorkspaceFeature f, bool on) {
    final out = {...current};
    if (on) {
      out.add(f);
      if (f == WorkspaceFeature.returns &&
          !out.contains(WorkspaceFeature.sales) &&
          !out.contains(WorkspaceFeature.purchases)) {
        out.add(WorkspaceFeature.sales);
      }
    } else {
      out.remove(f);
    }
    return normalize(out);
  }

  /// Is the permission / entry [key] (employee permission keys, e.g.
  /// `sales.create`, `falcon`, `reconciliation.inventory`) visible?
  static bool allows(WorkspaceProfile p, String key) {
    if (p.features == null) return true;
    final parent = key.split('.').first;
    bool on(WorkspaceFeature f) => p.has(f);
    switch (parent) {
      case 'sales':
        if (key == 'sales.returns') return on(WorkspaceFeature.sales) && on(WorkspaceFeature.returns);
        return on(WorkspaceFeature.sales);
      case 'purchases':
        if (key == 'purchases.returns') {
          return on(WorkspaceFeature.purchases) && on(WorkspaceFeature.returns);
        }
        return on(WorkspaceFeature.purchases);
      case 'returns':
        return on(WorkspaceFeature.returns);
      case 'invoices': // the invoices center and invoice designs
        return on(WorkspaceFeature.sales) || on(WorkspaceFeature.purchases);
      case 'inventory':
      case 'falcon':
      case 'inventory_cost':
      case 'inventory_profit':
        return on(WorkspaceFeature.inventory);
      case 'customers':
      case 'debts':
        return on(WorkspaceFeature.debts);
      case 'suppliers':
        // Suppliers live with purchases (owner, 01-12): what a business owes
        // its suppliers comes from what it buys from them.
        return on(WorkspaceFeature.debts) && on(WorkspaceFeature.purchases);
      case 'income':
      case 'expenses':
        return on(WorkspaceFeature.incomeExpense);
      case 'reconciliation':
        if (key == 'reconciliation.inventory') return on(WorkspaceFeature.inventory);
        if (key == 'reconciliation.bank' || key == 'reconciliation.equalize') {
          return on(WorkspaceFeature.reconciliation);
        }
        // The reconciliation hub: open while one of its cards is.
        return on(WorkspaceFeature.reconciliation) || on(WorkspaceFeature.inventory);
      case 'employees':
        return on(WorkspaceFeature.employees);
      case 'branches':
        return on(WorkspaceFeature.branches);
      default:
        return true; // home, banks, transactions, reports, Sara, settings...
    }
  }

  /// The feature that hides [key], for «why is it hidden» and the switch.
  static WorkspaceFeature? featureOf(String key) {
    final parent = key.split('.').first;
    return switch (parent) {
      'sales' => key == 'sales.returns' ? WorkspaceFeature.returns : WorkspaceFeature.sales,
      'purchases' => key == 'purchases.returns' ? WorkspaceFeature.returns : WorkspaceFeature.purchases,
      'returns' => WorkspaceFeature.returns,
      'invoices' => WorkspaceFeature.sales,
      'inventory' || 'falcon' || 'inventory_cost' || 'inventory_profit' => WorkspaceFeature.inventory,
      'customers' || 'debts' => WorkspaceFeature.debts,
      'suppliers' => WorkspaceFeature.purchases,
      'income' || 'expenses' => WorkspaceFeature.incomeExpense,
      'reconciliation' => key == 'reconciliation.inventory'
          ? WorkspaceFeature.inventory
          : WorkspaceFeature.reconciliation,
      'employees' => WorkspaceFeature.employees,
      'branches' => WorkspaceFeature.branches,
      _ => null,
    };
  }
}

// ─────────────────────────── activities & questions ───────────────────────────

/// A kind of business, with the features it usually needs: they come
/// preselected in the questions (the merchant still decides).
class WorkspaceActivity {
  final String id;
  final String icon; // Material icon name (resolved in the UI)
  final Set<WorkspaceFeature> preset;

  const WorkspaceActivity(this.id, this.icon, this.preset);
}

const _f = WorkspaceFeature.values;
const _s = WorkspaceFeature.sales,
    _p = WorkspaceFeature.purchases,
    _r = WorkspaceFeature.returns,
    _i = WorkspaceFeature.inventory,
    _d = WorkspaceFeature.debts,
    _ie = WorkspaceFeature.incomeExpense,
    _rc = WorkspaceFeature.reconciliation,
    _e = WorkspaceFeature.employees;

/// Every activity: retail of all kinds, food, health, industry, online,
/// services, home projects — mapped onto features FYONA really has.
const kWorkspaceActivities = <WorkspaceActivity>[
  WorkspaceActivity('grocery', 'local_grocery_store', {_s, _p, _r, _i, _d, _ie, _rc, _e}),
  WorkspaceActivity('retail', 'storefront', {_s, _p, _r, _i, _d, _ie, _rc, _e}),
  WorkspaceActivity('restaurant', 'restaurant', {_s, _p, _i, _ie, _e}),
  WorkspaceActivity('pharmacy', 'local_pharmacy', {_s, _p, _r, _i, _d, _ie, _rc, _e}),
  WorkspaceActivity('clinic', 'local_hospital', {_s, _p, _d, _ie, _rc, _e}),
  WorkspaceActivity('factory', 'precision_manufacturing', {_s, _p, _r, _i, _d, _ie, _rc, _e}),
  WorkspaceActivity('online', 'shopping_bag', {_s, _p, _r, _i, _d, _ie, _rc}),
  WorkspaceActivity('print', 'print', {_s, _p, _i, _d, _ie, _e}),
  WorkspaceActivity('wholesale', 'local_shipping', {_s, _p, _r, _i, _d, _ie, _rc, _e}),
  WorkspaceActivity('services', 'business_center', {_s, _d, _ie, _rc, _e}),
  WorkspaceActivity('home', 'cottage', {_s, _ie}),
  WorkspaceActivity('other', 'category', {..._f}),
];

WorkspaceActivity? workspaceActivity(String? id) {
  for (final a in kWorkspaceActivities) {
    if (a.id == id) return a;
  }
  return null;
}

/// One question: a few features to pick from (several at once), with
/// «كل ما سبق». Skipped → every option stays (owner, 01-12: only answers
/// customize the section).
class WorkspaceQuestion {
  final String id;
  final List<WorkspaceFeature> options;
  const WorkspaceQuestion(this.id, this.options);
}

const kWorkspaceQuestions = <WorkspaceQuestion>[
  WorkspaceQuestion('trade', [
    WorkspaceFeature.sales,
    WorkspaceFeature.purchases,
    WorkspaceFeature.returns,
    WorkspaceFeature.inventory,
  ]),
  WorkspaceQuestion('money', [
    WorkspaceFeature.debts,
    WorkspaceFeature.incomeExpense,
    WorkspaceFeature.reconciliation,
  ]),
  WorkspaceQuestion('team', [WorkspaceFeature.employees, WorkspaceFeature.branches]),
];

abstract final class WorkspaceQuestionnaire {
  /// What a question suggests for [activity] (everything when none / skipped).
  static Set<WorkspaceFeature> suggested(String? activity, WorkspaceQuestion q) {
    final a = workspaceActivity(activity);
    if (a == null) return q.options.toSet();
    return q.options.where(a.preset.contains).toSet();
  }

  /// The features from the answers: an answered question gives its picks,
  /// a skipped one all its options. Nothing answered → everything (null).
  static Set<WorkspaceFeature>? featuresFor(Map<String, Set<WorkspaceFeature>> answers) {
    if (answers.isEmpty) return null;
    final out = <WorkspaceFeature>{};
    for (final q in kWorkspaceQuestions) {
      out.addAll(answers[q.id] ?? q.options);
    }
    final n = WorkspaceRules.normalize(out);
    return n.length == WorkspaceFeature.values.length ? null : n;
  }

  /// Answers as stored in the profile (`question.feature: picked`).
  static Map<String, bool> encode(Map<String, Set<WorkspaceFeature>> answers) => {
        for (final q in kWorkspaceQuestions)
          if (answers.containsKey(q.id))
            for (final f in q.options) '${q.id}.${f.name}': answers[q.id]!.contains(f),
      };
}

/// The current customization for code without a Riverpod ref (Sara's screen
/// catalog, link fallback). Kept up to date by the profile provider.
abstract final class WorkspaceVisibility {
  static WorkspaceProfile current = WorkspaceProfile.all;

  /// Business route prefixes of each hideable feature.
  static const routes = <WorkspaceFeature, List<String>>{
    WorkspaceFeature.sales: ['/sales'],
    WorkspaceFeature.purchases: ['/purchases', '/suppliers', '/debts/suppliers'],
    WorkspaceFeature.returns: ['/returns'],
    WorkspaceFeature.inventory: ['/inventory', '/reconciliation/inventory'],
    WorkspaceFeature.debts: ['/debts', '/customers'],
    WorkspaceFeature.incomeExpense: ['/business/income-expense'],
    WorkspaceFeature.reconciliation: ['/reconciliation/bank'],
    WorkspaceFeature.employees: ['/employees'],
    WorkspaceFeature.branches: ['/branches'],
  };

  /// The hidden feature a route belongs to (null → shown).
  static WorkspaceFeature? hiddenFeatureOf(String route, [WorkspaceProfile? profile]) {
    final p = profile ?? current;
    if (p.features == null) return null;
    final path = route.split('?').first;
    if (path.endsWith('/view')) return null; // records stay readable
    for (final e in routes.entries) {
      if (p.has(e.key)) continue;
      if (e.value.any((prefix) => path == prefix || path.startsWith('$prefix/'))) return e.key;
    }
    if (path == '/invoices' || path.startsWith('/invoices/design')) {
      if (!p.has(WorkspaceFeature.sales) && !p.has(WorkspaceFeature.purchases)) {
        return WorkspaceFeature.sales;
      }
    }
    return null;
  }
}
