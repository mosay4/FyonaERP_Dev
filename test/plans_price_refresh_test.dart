import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/subscription/data/models/subscription_models.dart';
import 'package:fyona_flutter/features/subscription/di/subscription_providers.dart';
import 'package:fyona_flutter/features/subscription/domain/services/subscription_service.dart';
import 'package:fyona_flutter/features/subscription/presentation/providers/subscription_providers.dart';

class _Server extends SubscriptionServiceImpl {
  _Server() : super(apiClient: ApiClient(dio: Dio()));
  double price = 12.99;
  int calls = 0;
  @override
  Future<List<SubscriptionPlan>> getPlans() async {
    calls++;
    return [
      SubscriptionPlan.fromJson({'id': '1', 'name': 'Personal', 'package_type': 'personal', 'price_yearly': price}),
    ];
  }
}

/// Owner 05-12 (prompt 2/4): an admin price edit shows after one refresh,
/// without restarting the app; cache-first paint is kept.
void main() {
  test('server price change is visible within one refresh', () async {
    SharedPreferences.setMockInitialValues({});
    final server = _Server();
    final c = ProviderContainer(overrides: [subscriptionServiceProvider.overrideWithValue(server)]);
    addTearDown(c.dispose);
    final sub = c.listen(subscriptionPlansProvider, (_, _) {});
    addTearDown(sub.close);
    expect((await c.read(subscriptionPlansProvider.future)).single.priceYearly, 12.99);

    server.price = 9.99; // admin edit
    c.invalidate(subscriptionPlansProvider); // 60 s timer / pull / resume
    await c.read(subscriptionPlansProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((await c.read(subscriptionPlansProvider.future)).single.priceYearly, 9.99);

    // Unchanged answers do not loop.
    final before = server.calls;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.calls, before);
  });
}
