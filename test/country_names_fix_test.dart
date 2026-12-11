import 'package:country_picker/country_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/auth/auth2/widgets/phone_field.dart';

void main() {
  // country_picker's Arabic table swaps these (owner 11-12: +61 showed
  // «النمسا»).
  test('Arabic country names are not swapped', () {
    String ar(String code) => countryDisplayName(countryByCode(code), 'ar');
    expect(ar('AU'), 'أستراليا');
    expect(ar('AT'), 'النمسا');
    expect(ar('CA'), 'كندا');
    expect(ar('CM'), 'الكاميرون');
    expect(ar('KH'), 'كمبوديا');
    expect(countryByCode('AU').phoneCode, '61');
  });

  test('every Arabic name is unique', () {
    final seen = <String, String>{};
    for (final Country c in kAllCountries) {
      final n = countryDisplayName(c, 'ar');
      expect(seen[n], isNull, reason: '${c.countryCode} and ${seen[n]} both «$n»');
      seen[n] = c.countryCode;
    }
  });
}
