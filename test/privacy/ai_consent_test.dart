import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/privacy/ai_consent.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Records what actually leaves the device.
class _Sent extends Interceptor {
  final paths = <String>[];
  @override
  void onRequest(RequestOptions o, RequestInterceptorHandler h) {
    paths.add(o.path);
    h.resolve(Response(requestOptions: o, statusCode: 200, data: {}));
  }
}

void main() {
  late Dio dio;
  late _Sent sent;
  var asked = 0;

  setUp(() {
    AiConsent.requiredOverride = true; // the iPhone rule
    SharedPreferences.setMockInitialValues({});
    sent = _Sent();
    dio = Dio(BaseOptions(baseUrl: 'https://x.test'))
      ..interceptors.addAll([AiConsent.interceptor(), sent]);
    asked = 0;
  });
  tearDown(() {
    AiConsent.askOverride = null;
    AiConsent.requiredOverride = null;
  });

  test('declined: nothing reaches the AI, and the user is asked again next time', () async {
    AiConsent.askOverride = () async { asked++; return false; };
    for (final p in ['/ai/query', '/business-sara/query', '/inventory/falcon/analyze', '/inventory/falcon/chat']) {
      await expectLater(dio.post(p), throwsA(isA<DioException>().having((e) => e.error, 'error', 'ai_consent_declined')));
    }
    expect(sent.paths, isEmpty);
    expect(asked, 4);
    expect(await AiConsent.granted(), isFalse);
  });

  test('accepted once: remembered, later AI calls go straight through', () async {
    AiConsent.askOverride = () async { asked++; return true; };
    await Future.wait([dio.post('/ai/query'), dio.post('/business-sara/continue')]);
    await dio.post('/ai/import-mapping');
    expect(sent.paths, ['/ai/query', '/business-sara/continue', '/ai/import-mapping']);
    expect(asked, 1, reason: 'concurrent calls share one dialog');
    expect(await AiConsent.granted(), isTrue);
    // Withdrawn from Profile: asked again.
    await AiConsent.setGranted(false);
    AiConsent.askOverride = () async { asked++; return false; };
    await expectLater(dio.post('/ai/query'), throwsA(isA<DioException>()));
    expect(asked, 2);
  });

  test('other requests never ask', () async {
    AiConsent.askOverride = () async { asked++; return false; };
    await dio.get('/personal/summary');
    await dio.post('/sales');
    expect(asked, 0);
    expect(sent.paths, ['/personal/summary', '/sales']);
  });

  test('Android (owner 08-12): never asks, AI calls go straight through', () async {
    AiConsent.requiredOverride = false;
    AiConsent.askOverride = () async { asked++; return false; };
    await dio.post('/ai/query');
    await dio.post('/business-sara/query');
    expect(asked, 0);
    expect(sent.paths, ['/ai/query', '/business-sara/query']);
    expect(await AiConsent.granted(), isTrue);
  });

  test('the platform rule: iPhone asks, Android does not', () {
    AiConsent.requiredOverride = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(AiConsent.required, isTrue);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(AiConsent.required, isFalse);
    debugDefaultTargetPlatformOverride = null;
  });
}
