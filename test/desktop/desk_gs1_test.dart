// GS1 labels (owner 11-12): the item number finds the product; the batch, the
// dates and the separators are kept, and never guessed.
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desk_scan.dart';

const gs = '\x1D';
const gtin = '06281000000014'; // EAN-13 6281000000014

void main() {
  test('the check digits used here are right', () {
    expect(gtinValid(gtin), isTrue);
    expect(gtinValid('6281000000014'), isTrue);
    expect(gtinValid('6281000000015'), isFalse);
    expect(gtinValid('036000291452'), isTrue);
    expect(gtinValid('96385074'), isTrue);
  });

  test('batch, expiry, serial; separators kept in the raw label', () {
    final raw = '01${gtin}10AB-17/9${gs}17271231${gs}21SN00012';
    for (final kind in [']C1', ']d2', ']Q3', ']e0', '']) {
      final s = DeskScan.parse('$kind$raw\r');
      expect(s.code, '6281000000014', reason: kind);
      expect(s.raw, raw, reason: kind);
      expect(s.gs1!.lot, 'AB-17/9');
      expect(s.gs1!.expiry, DateTime(2027, 12, 31));
      expect(s.gs1!.serial, 'SN00012');
      expect(s.gs1!.uncertain, isFalse);
    }
  });

  test('day 00 is the last day of the month; best-before stands in', () {
    expect(DeskScan.parse('01${gtin}17280200').gs1!.expiry, DateTime(2028, 2, 29));
    expect(DeskScan.parse('01${gtin}15270630').gs1!.expiry, DateTime(2027, 6, 30));
    expect(gs1Date('991301'), isNull);
    expect(gs1Date('270231'), isNull);
  });

  test('no separators sent: nothing is guessed, the product still matches', () {
    final s = DeskScan.parse('01${gtin}10ABC17271231');
    expect(s.code, '6281000000014');
    expect(s.gs1!.uncertain, isTrue);
    expect(s.gs1!.lot, isNull);
    expect(s.gs1!.expiry, isNull);
    expect(s.gs1!.fields, [('01', gtin), ('10', 'ABC17271231')]);
    // Dates first, the batch last: nothing is hidden.
    final clear = DeskScan.parse('01${gtin}1727123110ABC');
    expect(clear.gs1!.lot, 'ABC');
    expect(clear.gs1!.expiry, DateTime(2027, 12, 31));
  });

  test('weight, count and unknown-to-us fields are all kept', () {
    final s = DeskScan.parse(']C101${gtin}3103001250${gs}3724${gs}91shelf-4');
    expect(s.gs1!.fields, [
      ('01', gtin),
      ('3103', '001250'),
      ('37', '24'),
      ('91', 'shelf-4'),
    ]);
  });

  test('a carton number stays a carton number', () {
    final digits = '1628100000001';
    final carton = [
      for (var d = 0; d < 10; d++) '$digits$d',
    ].firstWhere(gtinValid);
    expect(DeskScan.parse(']C101$carton').code, carton);
    expect(deskLookupKeys(carton), [carton]);
  });

  test('written with brackets, and as a GS1 web link', () {
    final b = DeskScan.parse('(01)$gtin(17)271231(10)L5');
    expect((b.code, b.gs1!.lot), ('6281000000014', 'L5'));
    final l = DeskScan.parse('https://id.gs1.org/01/$gtin/10/L5?17=271231');
    expect((l.code, l.gs1!.lot, l.gs1!.expiry),
        ('6281000000014', 'L5', DateTime(2027, 12, 31)));
  });

  test('ordinary codes are left exactly as they are', () {
    for (final code in [
      '6281000123456',
      '96385074',
      '036000291452',
      '0123456789',
      '0112345678901234', // «01» but not a valid item number
      'FY-01 \$/+%.A',
      '1012345',
      'INV-2026-00017',
      'https://fyona.app/p?id=7&q=عصير',
    ]) {
      final s = DeskScan.parse('$code\r\n');
      expect((s.code, s.gs1), (code, null));
    }
  });

  test('the same number in its other written forms', () {
    expect(deskLookupKeys('036000291452'),
        containsAll(['036000291452', '0036000291452', '00036000291452']));
    expect(deskLookupKeys('0036000291452'), contains('036000291452'));
    expect(upcEToA('04252614'), '042100005264');
    expect(deskLookupKeys('04252614'), contains('042100005264'));
    expect(deskLookupKeys('AB-12'), ['AB-12']);
    expect(deskLookupKeys('6281000000014').first, '6281000000014');
  });
}
