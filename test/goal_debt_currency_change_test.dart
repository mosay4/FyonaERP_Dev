// Owner 11-12: a goal created in old Yemeni rial (3000) received 200 USD and
// completed; changing its currency to USD made the 200 disappear. Editing
// must keep what was saved/paid and convert it to the new currency.
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/database/repositories/personal_cache_repository.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/core/services/currency/currency_engine.dart';
import 'package:fyona_flutter/features/personal/data/models/personal_models.dart';
import 'package:fyona_flutter/features/personal/domain/services/personal_finance_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/personal_ledger_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  Future<CurrencyEngine> engine() async {
    // per 1 USD
    SharedPreferences.setMockInitialValues({
      'currency_engine_cache_time': DateTime.now().toIso8601String(),
      'currency_engine_cache': jsonEncode({
        'version': 2,
        'approved': true,
        'global_rates': {'USD': 1.0, 'SAR': 3.75},
        'yemen_sanaa': {
          'USD': {'average': 530.0},
        },
        'yemen_aden': <String, dynamic>{},
        'last_updated': DateTime.now().toIso8601String(),
        'source': 'test',
        'fetched_at': DateTime.now().toIso8601String(),
      }),
    });
    final e = CurrencyEngine(apiClient: null);
    await e.load();
    return e;
  }

  PersonalFinanceService service() {
    final svc = PersonalFinanceService(
      apiClient: ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://127.0.0.1:9'))),
      cache: PersonalCacheRepository(),
    );
    svc.setUserId(7);
    return svc;
  }

  Future<void> clean() async {
    await (await testLedger()).rawDelete('DELETE FROM personal_entity_cache');
    await (await testLedger()).rawDelete('DELETE FROM sync_queue');
  }

  setUp(clean);
  tearDown(clean);

  Future<Map<String, dynamic>> row(String type, String name, String field) async {
    final all = await PersonalCacheRepository().getCollection(7, type);
    return Map<String, dynamic>.from(all.firstWhere((r) => '${r[field]}' == name));
  }

  Future<String> usdBank(PersonalFinanceService svc) async {
    await svc.addBankAccount(bankName: 'USD Bank', currency: 'USD', openingBalance: 1000);
    return '${(await row('personal_bank_account', 'USD Bank', 'bank_name'))['id']}';
  }

  test('goal: saved amount is kept and converted when the currency changes', () async {
    final fx = await engine();
    final svc = service();
    await svc.addSavingsGoal(SavingsGoal(id: '', name: 'Car', targetAmount: 3000, currency: 'YER_OLD'));
    var g = await row('personal_savings_goal', 'Car', 'name');
    final id = '${g['id']}';
    // 200 USD paid from a USD bank = 106,000 old rial credited (complete)
    final bank = await usdBank(svc);
    await svc.contributeToGoal(id, 200, goalAmount: 106000, currency: 'USD', bankAccountId: bank);
    g = await row('personal_savings_goal', 'Car', 'name');
    expect((g['current_amount'] as num).toDouble(), 106000.0);
    expect(g['is_completed'], isTrue);
    // the owner's edit: same form (no saved amount in it), currency → USD
    await svc.updateSavingsGoal(SavingsGoal(id: id, name: 'Car', targetAmount: 3000, currency: 'USD'),
        currencyEngine: fx);
    g = await row('personal_savings_goal', 'Car', 'name');
    expect(g['currency'], 'USD');
    expect((g['current_amount'] as num).toDouble(), 200.0);
    expect(g['is_completed'], isFalse); // 200 of 3000 USD
    // renaming afterwards keeps the 200
    await svc.updateSavingsGoal(SavingsGoal(id: id, name: 'Car 2', targetAmount: 3000, currency: 'USD'),
        currencyEngine: fx);
    g = await row('personal_savings_goal', 'Car 2', 'name');
    expect((g['current_amount'] as num).toDouble(), 200.0);
  });

  test('debt: paid part is converted to the new currency', () async {
    final fx = await engine();
    final svc = service();
    await svc.addDebt(PersonalDebt(id: '', type: 'payable', personName: 'Ali', amount: 3000, currency: 'YER_OLD'));
    var d = await row('personal_debt', 'Ali', 'person_name');
    final id = '${d['id']}';
    final bank = await usdBank(svc);
    await svc.payDebt(id, 2, DateTime.now(), method: 'bank', bankAccountId: bank, currency: 'USD', debtAmount: 1060);
    d = await row('personal_debt', 'Ali', 'person_name');
    expect((d['paid'] as num).toDouble(), 1060.0);
    await svc.updateDebt(PersonalDebt(id: id, type: 'payable', personName: 'Ali', amount: 3000, currency: 'USD'),
        currencyEngine: fx);
    d = await row('personal_debt', 'Ali', 'person_name');
    expect(d['currency'], 'USD');
    expect((d['paid'] as num).toDouble(), 2.0); // 1060 old rial = 2 USD
    expect((d['remaining'] as num).toDouble(), 2998.0);
  });

  test('no rate: refused, nothing changes', () async {
    final fx = await engine();
    final svc = service();
    await svc.addSavingsGoal(SavingsGoal(id: '', name: 'Trip', targetAmount: 100, currency: 'SAR'));
    final id = '${(await row('personal_savings_goal', 'Trip', 'name'))['id']}';
    final bank = await usdBank(svc);
    await svc.contributeToGoal(id, 50 / 3.75, goalAmount: 50, currency: 'USD', bankAccountId: bank);
    await expectLater(
      svc.updateSavingsGoal(SavingsGoal(id: id, name: 'Trip', targetAmount: 100, currency: 'XYZ'), currencyEngine: fx),
      throwsA(isA<MissingExchangeRate>()),
    );
    final g = await row('personal_savings_goal', 'Trip', 'name');
    expect(g['currency'], 'SAR');
    expect((g['current_amount'] as num).toDouble(), 50.0);
  });
}
