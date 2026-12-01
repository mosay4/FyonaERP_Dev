// Sara ↔ Smart Workspace (owner, 01-12). Pure Dart, unit-tested.
//
//  * Asked about a hidden feature («وين المخزون؟») → Sara says it is hidden
//    by the customization (data kept) and offers the switch, highlighted.
//  * Asked to show / hide features or to re-customize for an activity →
//    Sara lists the exact changes and applies them only after the user
//    confirms (fingerprint or protection code — see workspace_sara_apply).
//  * Sara herself is never hidden.

import 'workspace_features.dart';

class WorkspaceSaraReply {
  final String text;

  /// «افتح تخصيص الأعمال» with this switch highlighted.
  final WorkspaceFeature? focus;

  /// The confirmed change to apply (null features → everything).
  final WorkspaceChange? change;

  const WorkspaceSaraReply(this.text, {this.focus, this.change});
}

class WorkspaceChange {
  final Set<WorkspaceFeature>? features;
  final String? activity;
  const WorkspaceChange(this.features, {this.activity});

  Map<String, dynamic> toParams() => {
        'features': features == null ? null : [for (final f in features!) f.name],
        'activity': ?activity,
      };

  static WorkspaceChange fromParams(Map<String, dynamic> p) {
    final list = p['features'];
    return WorkspaceChange(
      list is List ? {for (final n in list) ?WorkspaceFeature.byName('$n')} : null,
      activity: p['activity'] as String?,
    );
  }
}

abstract final class WorkspaceSara {
  static String _norm(String s) {
    var t = s.toLowerCase().replaceAll(RegExp('[ً-ْـ]'), '');
    const map = {'أ': 'ا', 'إ': 'ا', 'آ': 'ا', 'ى': 'ي', 'ة': 'ه', 'ؤ': 'و', 'ئ': 'ي'};
    map.forEach((k, v) => t = t.replaceAll(k, v));
    return ' ${t.replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ').replaceAll(RegExp(r'\s+'), ' ').trim()} ';
  }

  /// Longest phrases first: «مطابقه المخزون» is inventory, not bank matching.
  static const _featureWords = <(String, WorkspaceFeature)>[
    ('مطابقه المخزون', WorkspaceFeature.inventory),
    ('مطابقه البنوك', WorkspaceFeature.reconciliation),
    ('مطابقه البنك', WorkspaceFeature.reconciliation),
    ('bank reconciliation', WorkspaceFeature.reconciliation),
    ('stock count', WorkspaceFeature.inventory),
    ('الدخل والمصروفات', WorkspaceFeature.incomeExpense),
    ('الدخل والمصاريف', WorkspaceFeature.incomeExpense),
    ('income and expenses', WorkspaceFeature.incomeExpense),
    ('فواتير البيع', WorkspaceFeature.sales),
    ('فواتير الشراء', WorkspaceFeature.purchases),
    ('فاتوره البيع', WorkspaceFeature.sales),
    ('فاتوره الشراء', WorkspaceFeature.purchases),
    ('المخزون', WorkspaceFeature.inventory),
    ('مخزون', WorkspaceFeature.inventory),
    ('المخزن', WorkspaceFeature.inventory),
    ('المستودع', WorkspaceFeature.inventory),
    ('المنتجات', WorkspaceFeature.inventory),
    ('الاصناف', WorkspaceFeature.inventory),
    ('الصقر', WorkspaceFeature.inventory),
    ('الجرد', WorkspaceFeature.inventory),
    ('inventory', WorkspaceFeature.inventory),
    ('stock', WorkspaceFeature.inventory),
    ('products', WorkspaceFeature.inventory),
    ('falcon', WorkspaceFeature.inventory),
    ('المرتجعات', WorkspaceFeature.returns),
    ('مرتجعات', WorkspaceFeature.returns),
    ('المرتجع', WorkspaceFeature.returns),
    ('returns', WorkspaceFeature.returns),
    ('المبيعات', WorkspaceFeature.sales),
    ('مبيعات', WorkspaceFeature.sales),
    ('sales', WorkspaceFeature.sales),
    ('المشتريات', WorkspaceFeature.purchases),
    ('مشتريات', WorkspaceFeature.purchases),
    ('purchases', WorkspaceFeature.purchases),
    ('الديون', WorkspaceFeature.debts),
    ('ديون', WorkspaceFeature.debts),
    ('العملاء', WorkspaceFeature.debts),
    ('الموردين', WorkspaceFeature.purchases),
    ('debts', WorkspaceFeature.debts),
    ('customers', WorkspaceFeature.debts),
    ('suppliers', WorkspaceFeature.purchases),
    ('المصروفات', WorkspaceFeature.incomeExpense),
    ('المصاريف', WorkspaceFeature.incomeExpense),
    ('expenses', WorkspaceFeature.incomeExpense),
    ('الموظفين', WorkspaceFeature.employees),
    ('موظفين', WorkspaceFeature.employees),
    ('الرواتب', WorkspaceFeature.employees),
    ('employees', WorkspaceFeature.employees),
    ('payroll', WorkspaceFeature.employees),
    ('الفروع', WorkspaceFeature.branches),
    ('فروع', WorkspaceFeature.branches),
    ('branches', WorkspaceFeature.branches),
  ];

  // Explicit verbs only: «ابي اعرف كم مبيعاتي» is a question, not a switch.
  static const _enable = [
    'فعل', 'فعلي', 'فعليه', 'فعليها', 'تفعيل', 'اظهر', 'اظهري', 'اظهار', 'رجعي',
    'enable', 'turn on', 'activate', 'unhide', 'bring back',
  ];
  static const _hide = [
    'اخف', 'اخفي', 'اخفاء', 'طفي', 'عطل', 'عطلي', 'تعطيل', 'شيلي',
    'ما ابي', 'ماابي', 'ما احتاج', 'مااحتاج', 'hide', 'disable', 'turn off',
  ];
  static const _all = ['كل المميزات', 'جميع المميزات', 'كل الميزات', 'جميع الميزات', 'all features', 'everything'];
  static const _customize = ['خصص', 'خصصي', 'تخصيص', 'رتب', 'رتبي', 'customize', 'set up'];
  static const _where = [
    'وين', 'فين', 'ليش', 'لماذا', 'ليه', 'ما اشوف', 'مااشوف', 'ما القى', 'مالقى', 'اختفت', 'اختفى', 'اختفي',
    'مخفي', 'مخفيه', 'ما يظهر', 'ما تظهر', 'راح', 'راحت', 'where', 'why', 'missing', 'hidden', "can't find",
    'cannot find', 'disappeared', 'افتح', 'open',
  ];

  static const _activityWords = <(String, String)>[
    ('سوبرماركت', 'grocery'), ('بقاله', 'grocery'), ('grocery', 'grocery'), ('supermarket', 'grocery'),
    ('مطعم', 'restaurant'), ('كافيه', 'restaurant'), ('restaurant', 'restaurant'), ('cafe', 'restaurant'),
    ('صيدليه', 'pharmacy'), ('pharmacy', 'pharmacy'),
    ('مستشفى', 'clinic'), ('عياده', 'clinic'), ('clinic', 'clinic'), ('hospital', 'clinic'),
    ('مصنع', 'factory'), ('ورشه', 'factory'), ('factory', 'factory'),
    ('متجر الكتروني', 'online'), ('online store', 'online'),
    ('مطبعه', 'print'), ('print shop', 'print'),
    ('جمله', 'wholesale'), ('توزيع', 'wholesale'), ('wholesale', 'wholesale'),
    ('مشروع منزلي', 'home'), ('home business', 'home'),
    ('شركه خدمات', 'services'), ('services', 'services'),
    ('متجر', 'retail'), ('محل', 'retail'), ('shop', 'retail'), ('store', 'retail'),
  ];

  static final _latin = RegExp(r"^[a-z0-9 ']+$");

  /// Arabic words may carry a prefix («للمخزون», «لمطعم»): contained is
  /// enough. English words need a word start.
  static bool _in(String t, String word) {
    final w = _norm(word).trim();
    return _latin.hasMatch(w) ? t.contains(' $w') : t.contains(w);
  }

  static bool _has(String t, List<String> words) => words.any((w) => _in(t, w));

  static Set<WorkspaceFeature> _features(String t) {
    final out = <WorkspaceFeature>{};
    var rest = t;
    for (final (w, f) in _featureWords) {
      if (_in(rest, w)) {
        out.add(f);
        rest = rest.replaceAll(_norm(w).trim(), ' ');
      }
    }
    return out;
  }

  static String? _activity(String t) {
    for (final (w, id) in _activityWords) {
      if (_in(t, w)) return id;
    }
    return null;
  }

  static String _names(Iterable<WorkspaceFeature> fs, bool arabic, String Function(WorkspaceFeature, bool) name) =>
      fs.map((f) => name(f, arabic)).join(arabic ? '، ' : ', ');

  /// Sara's local answer, or null when the message is not about the
  /// customization (it then goes to Sara as usual).
  static WorkspaceSaraReply? reply(
    String message,
    WorkspaceProfile profile, {
    required bool arabic,
    required bool canCustomize,
    required String Function(String key, {Map<String, Object?>? params}) text,
    required String Function(WorkspaceFeature f, bool arabic) name,
  }) {
    final t = _norm(message);
    if (t.trim().isEmpty) return null;
    final feats = _features(t);
    final wantsAll = _has(t, _all);
    final activity = _has(t, _customize) ? _activity(t) : null;
    final hide = _has(t, _hide);
    final enable = !hide && _has(t, _enable);

    // «وين المخزون؟ / ليش المخزون مخفي؟» about a hidden feature: explain.
    final hiddenAsked = feats.where((f) => !profile.has(f)).toList();
    if (hiddenAsked.isNotEmpty && !enable && !wantsAll && activity == null && _has(t, _where)) {
      return WorkspaceSaraReply(
        text('saraHidden', params: {'feature': name(hiddenAsked.first, arabic)}),
        focus: hiddenAsked.first,
      );
    }

    Set<WorkspaceFeature>? target;
    if (wantsAll && (enable || _has(t, _customize) || !hide)) {
      target = null;
    } else if (activity != null) {
      target = workspaceActivity(activity)!.preset;
    } else if ((enable || hide) && feats.isNotEmpty) {
      var next = profile.enabled;
      for (final f in feats) {
        next = WorkspaceRules.toggle(next, f, enable);
      }
      target = next;
    } else {
      // A question about a hidden feature: explain and offer the switch.
      final hidden = feats.where((f) => !profile.has(f)).toList();
      if (hidden.isNotEmpty && (_has(t, _where) || feats.length == hidden.length && t.trim().split(' ').length <= 4)) {
        final f = hidden.first;
        return WorkspaceSaraReply(
          text('saraHidden', params: {'feature': name(f, arabic)}),
          focus: f,
        );
      }
      return null;
    }

    if (!canCustomize) return WorkspaceSaraReply(text('saraOwnerOnly'));
    final before = profile.enabled;
    final after = target ?? WorkspaceFeature.values.toSet();
    final on = after.difference(before);
    final off = before.difference(after);
    if (on.isEmpty && off.isEmpty && activity == null) {
      // An explicit request that is already true is answered; anything else
      // goes to Sara as a normal question.
      return wantsAll || enable || hide ? WorkspaceSaraReply(text('saraNothing')) : null;
    }
    final lines = <String>[
      if (target == null && !profile.showsEverything) text('saraAllLine'),
      if (target != null && on.isNotEmpty) text('saraEnableLine', params: {'list': _names(on, arabic, name)}),
      if (target != null && off.isNotEmpty) text('saraHideLine', params: {'list': _names(off, arabic, name)}),
    ];
    if (lines.isEmpty) return WorkspaceSaraReply(text('saraNothing'));
    return WorkspaceSaraReply(
      text('saraProposal', params: {'changes': lines.join('\n')}),
      focus: (on.isNotEmpty ? on : off).firstOrNull,
      change: WorkspaceChange(target, activity: activity),
    );
  }
}
