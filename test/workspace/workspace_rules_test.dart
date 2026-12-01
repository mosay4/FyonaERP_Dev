import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/workspace/domain/workspace_features.dart';
import 'package:fyona_flutter/features/workspace/domain/workspace_sara.dart';
import 'package:fyona_flutter/features/workspace/presentation/workspace_strings.dart';

/// FYONA Smart Workspace (owner, 01-12): rules, questions and Sara.
void main() {
  WorkspaceProfile only(Set<WorkspaceFeature> f) => WorkspaceProfile(features: f, at: 1);

  group('visibility rules', () {
    test('no customization → everything shows (existing accounts unchanged)', () {
      for (final key in ['sales.create', 'inventory', 'falcon', 'debts', 'employees', 'branches.view']) {
        expect(WorkspaceRules.allows(WorkspaceProfile.all, key), isTrue, reason: key);
      }
    });

    test('hiding inventory hides Falcon, stock count and inventory rights', () {
      final p = only(WorkspaceFeature.values.toSet()..remove(WorkspaceFeature.inventory));
      for (final key in ['inventory', 'inventory.add', 'falcon', 'reconciliation.inventory', 'inventory_cost.read']) {
        expect(WorkspaceRules.allows(p, key), isFalse, reason: key);
      }
      // Bank reconciliation and the hub stay.
      expect(WorkspaceRules.allows(p, 'reconciliation.bank'), isTrue);
      expect(WorkspaceRules.allows(p, 'reconciliation'), isTrue);
    });

    test('core features can never be hidden', () {
      final p = only({});
      for (final key in ['dashboard', 'banks', 'banks.details', 'transactions', 'reports.view', 'ai', 'notifications']) {
        expect(WorkspaceRules.allows(p, key), isTrue, reason: key);
      }
    });

    test('returns follow sales / purchases', () {
      expect(WorkspaceRules.normalize({WorkspaceFeature.returns}), isEmpty);
      final on = WorkspaceRules.toggle({}, WorkspaceFeature.returns, true);
      expect(on, containsAll([WorkspaceFeature.returns, WorkspaceFeature.sales]));
      final off = WorkspaceRules.toggle(
          {WorkspaceFeature.sales, WorkspaceFeature.returns}, WorkspaceFeature.sales, false);
      expect(off, isNot(contains(WorkspaceFeature.returns)));
      final p = only({WorkspaceFeature.purchases, WorkspaceFeature.returns});
      expect(WorkspaceRules.allows(p, 'purchases.returns'), isTrue);
      expect(WorkspaceRules.allows(p, 'sales.returns'), isFalse);
    });

    test('the invoices center stays while sales or purchases show', () {
      expect(WorkspaceRules.allows(only({WorkspaceFeature.purchases}), 'invoices'), isTrue);
      expect(WorkspaceRules.allows(only({WorkspaceFeature.inventory}), 'invoices'), isFalse);
    });

    test('records stay readable: «/view» routes are never hidden', () {
      final p = only({});
      expect(WorkspaceVisibility.hiddenFeatureOf('/sales/view?id=1', p), isNull);
      expect(WorkspaceVisibility.hiddenFeatureOf('/sales/add', p), WorkspaceFeature.sales);
      expect(WorkspaceVisibility.hiddenFeatureOf('/inventory/falcon', p), WorkspaceFeature.inventory);
      expect(WorkspaceVisibility.hiddenFeatureOf('/reconciliation/inventory', p), WorkspaceFeature.inventory);
      expect(WorkspaceVisibility.hiddenFeatureOf('/banks', p), isNull);
      expect(WorkspaceVisibility.hiddenFeatureOf('/personal/debts', p), isNull);
    });

    test('profile survives JSON (sync between devices)', () {
      final p = WorkspaceProfile(
          features: {WorkspaceFeature.sales, WorkspaceFeature.debts},
          activity: 'restaurant',
          answers: const {'stock': false},
          at: 42);
      final back = WorkspaceProfile.fromJson(p.toJson());
      expect(back.enabled, p.enabled);
      expect(back.activity, 'restaurant');
      expect(back.answers, {'stock': false});
      expect(back.at, 42);
      expect(WorkspaceProfile.fromJson({'features': null}).showsEverything, isTrue);
      expect(WorkspaceProfile.fromJson({'features': ['sales', 'nonsense']}).enabled, {WorkspaceFeature.sales});
    });
  });

  group('questions', () {
    test('a supermarket is asked only what its activity does not answer', () {
      final qs = WorkspaceQuestionnaire.questionsFor('grocery', {}).map((q) => q.id);
      expect(qs, ['credit', 'team', 'branches']);
      final f = WorkspaceQuestionnaire.featuresFor('grocery', {'credit': true, 'team': false, 'branches': false});
      expect(f, containsAll([WorkspaceFeature.inventory, WorkspaceFeature.sales, WorkspaceFeature.returns]));
      expect(f, isNot(contains(WorkspaceFeature.employees)));
      expect(f, isNot(contains(WorkspaceFeature.branches)));
    });

    test('branching: no stock → no «returns» question and no returns', () {
      final asked = WorkspaceQuestionnaire.questionsFor('other', {'stock': false}).map((q) => q.id);
      expect(asked, isNot(contains('returns')));
      final f = WorkspaceQuestionnaire.featuresFor('other', {'stock': false});
      expect(f, isNot(contains(WorkspaceFeature.inventory)));
      expect(f, isNot(contains(WorkspaceFeature.returns)));
    });

    test('a home business starts small; a clinic has no stock unless it says so', () {
      final home = WorkspaceQuestionnaire.featuresFor('home', {});
      expect(home, {WorkspaceFeature.sales, WorkspaceFeature.incomeExpense});
      expect(WorkspaceQuestionnaire.featuresFor('clinic', {}), isNot(contains(WorkspaceFeature.inventory)));
      expect(WorkspaceQuestionnaire.featuresFor('clinic', {'stock': true}), contains(WorkspaceFeature.inventory));
    });

    test('every activity and question has its texts in both languages', () {
      for (final arabic in [true, false]) {
        for (final a in kWorkspaceActivities) {
          for (final k in ['act_${a.id}', 'act_${a.id}_help']) {
            expect(wsText(k, arabic: arabic), isNot(k), reason: k);
          }
        }
        for (final q in kWorkspaceQuestions) {
          for (final k in ['q_${q.id}', 'q_${q.id}_help']) {
            expect(wsText(k, arabic: arabic), isNot(k), reason: k);
          }
        }
        for (final f in WorkspaceFeature.values) {
          for (final k in ['f_${f.name}', 'f_${f.name}_help']) {
            expect(wsText(k, arabic: arabic), isNot(k), reason: k);
          }
        }
      }
    });
  });

  group('Sara', () {
    WorkspaceSaraReply? ask(String msg, WorkspaceProfile p, {bool can = true}) => WorkspaceSara.reply(
          msg,
          p,
          arabic: true,
          canCustomize: can,
          text: (k, {params}) => wsText(k, arabic: true, params: params),
          name: (f, ar) => wsFeatureName(f, arabic: ar),
        );

    final noStock = only(WorkspaceFeature.values.toSet()..remove(WorkspaceFeature.inventory));

    test('«وين المخزون؟» when hidden → why, and the switch', () {
      final r = ask('وين المخزون؟ ما اشوفه', noStock)!;
      expect(r.text, contains('مخفية'));
      expect(r.focus, WorkspaceFeature.inventory);
      expect(r.change, isNull);
    });

    test('«ليش المخزون مخفي؟» is a question, not a request', () {
      final r = ask('ليش المخزون مخفي؟', noStock)!;
      expect(r.change, isNull);
      expect(r.focus, WorkspaceFeature.inventory);
    });

    test('«فعّلي المخزون» → a proposal that needs confirmation', () {
      final r = ask('فعّلي المخزون لو سمحتي', noStock)!;
      expect(r.change, isNotNull);
      expect(r.change!.features, contains(WorkspaceFeature.inventory));
      expect(r.text, contains('تفعيل'));
    });

    test('«اخفي المرتجعات والموظفين» → both hidden in one change', () {
      final r = ask('اخفي المرتجعات والموظفين', WorkspaceProfile.all)!;
      expect(r.change!.features, isNot(contains(WorkspaceFeature.returns)));
      expect(r.change!.features, isNot(contains(WorkspaceFeature.employees)));
      expect(r.change!.features, contains(WorkspaceFeature.sales));
    });

    test('«مطابقة المخزون» is inventory, not bank matching', () {
      final r = ask('اخف مطابقة المخزون', WorkspaceProfile.all)!;
      expect(r.change!.features, isNot(contains(WorkspaceFeature.inventory)));
      expect(r.change!.features, contains(WorkspaceFeature.reconciliation));
    });

    test('«خصص الأعمال لمطعم» → the restaurant preset', () {
      final r = ask('خصص قسم الأعمال لمطعم', WorkspaceProfile.all)!;
      expect(r.change!.activity, 'restaurant');
      expect(r.change!.features, workspaceActivity('restaurant')!.preset);
    });

    test('«رجّعي كل المميزات» → everything', () {
      final r = ask('اظهري جميع المميزات', noStock)!;
      expect(r.change, isNotNull);
      expect(r.change!.features, isNull);
    });

    test('normal questions are left to Sara', () {
      expect(ask('كم مبيعاتي اليوم؟', WorkspaceProfile.all), isNull);
      expect(ask('ابي اعرف رصيد البنك', WorkspaceProfile.all), isNull);
      expect(ask('سجلي فاتورة بيع لأحمد', WorkspaceProfile.all), isNull);
    });

    test('an employee is told only the owner can change it', () {
      final r = ask('فعّل المخزون', noStock, can: false)!;
      expect(r.change, isNull);
      expect(r.text, contains('صاحب الحساب'));
    });

    test('change params survive the chat history', () {
      final c = WorkspaceChange({WorkspaceFeature.sales}, activity: 'home');
      final back = WorkspaceChange.fromParams(c.toParams());
      expect(back.features, {WorkspaceFeature.sales});
      expect(back.activity, 'home');
      expect(WorkspaceChange.fromParams(const WorkspaceChange(null).toParams()).features, isNull);
    });
  });
}
