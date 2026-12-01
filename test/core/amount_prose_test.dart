import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/utils/currency_formatter.dart';

/// Sara's notifications read «300 دولار أمريكي», not «دولار أمريكي 300»
/// (owner, 01-12).
void main() {
  test('an amount in a sentence: the number, then the currency', () {
    final s = formatAmountProse(300, 'USD', locale: 'ar');
    expect(s, startsWith('300 '));
    expect(s, isNot(startsWith('دولار')));
    expect(formatAmount(300, 'USD', locale: 'ar'), endsWith(' 300'));
  });

  test('the owner\'s exact sentence', () {
    final ar = jsonDecode(File('assets/l10n/app_ar.arb').readAsStringSync()) as Map;
    final body = (ar['saraNotifBillShortDebt'] as String)
        .replaceAll('{name}', 'يحيى')
        .replaceAll('{amount}', formatAmountProse(300, 'USD', locale: 'ar'))
        .replaceAll('{when}', ar['saraNotifWhenToday'] as String)
        .replaceAll('{short}', formatAmountProse(280, 'USD', locale: 'ar'));
    final usd = currencySymbol('USD', locale: 'ar');
    expect(body,
        'دين «يحيى» (300 $usd) موعدها اليوم، ورصيدك ما يغطيها — ناقصك تقريباً 280 $usd.');
  });
}
