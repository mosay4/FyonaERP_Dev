import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/employees/presentation/pages/employee_detail_page.dart';
import 'package:fyona_flutter/features/employees/presentation/providers/employee_providers.dart';
import 'package:fyona_flutter/features/employees/presentation/widgets/employee_link_badge.dart';

/// Owner 09-12: the employee shows ONLY the link state — green linked,
/// yellow waiting, red not linked. «متصل / غير متصل» is gone, and a refused
/// request is a notification only: the employee is «غير مرتبط» again and can
/// be linked once more.
Future<void> _open(WidgetTester tester, Map<String, dynamic> employee) async {
  tester.view.physicalSize = const Size(400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      employeesProvider.overrideWith((ref) async => [
        {'id': 'e1', 'full_name': 'موظف', 'salary': 0, 'salary_currency': 'SAR',
          'permissions': <String, dynamic>{}, ...employee},
      ]),
    ],
    child: const MaterialApp(home: Directionality(
      textDirection: TextDirection.rtl, child: EmployeeDetailPage(id: 'e1'))),
  ));
  await tester.pumpAndSettle();
}

Color _border(WidgetTester tester, EmployeeLinkState state) {
  final box = tester.widget<Container>(find.byKey(Key('employee-link-state-${state.name}')));
  return ((box.decoration as BoxDecoration).border as Border).top.color;
}

void main() {
  test('the three states', () {
    expect(employeeLinkState({'status': 'linked', 'online': false}), EmployeeLinkState.linked);
    expect(employeeLinkState({'status': 'local', 'invitation': {'status': 'pending'}}),
        EmployeeLinkState.pending);
    expect(employeeLinkState({'status': 'local', 'invitation': {'status': 'rejected'}}),
        EmployeeLinkState.unlinked);
    expect(employeeLinkState({'status': 'local'}), EmployeeLinkState.unlinked);
    // Linked wins over an old request row.
    expect(employeeLinkState({'status': 'linked', 'invitation': {'status': 'rejected'}}),
        EmployeeLinkState.linked);
  });

  testWidgets('linked: green «مرتبط», no presence, no link button', (tester) async {
    await _open(tester, {'status': 'linked', 'online': true});
    expect(find.text('مرتبط'), findsOneWidget);
    expect(_border(tester, EmployeeLinkState.linked), EmployeeLinkBadge.linkedColor);
    expect(find.textContaining('متصل'), findsNothing);
    expect(find.text('ربط الموظف'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('waiting: yellow «قيد الانتظار», no link button', (tester) async {
    await _open(tester, {'status': 'local', 'invitation': {'status': 'pending'}});
    expect(find.text('قيد الانتظار'), findsOneWidget);
    expect(_border(tester, EmployeeLinkState.pending), EmployeeLinkBadge.pendingColor);
    expect(find.text('ربط الموظف'), findsNothing);
  });

  testWidgets('refused: back to red «غير مرتبط» with the link button', (tester) async {
    await _open(tester, {'status': 'local', 'invitation': {'status': 'rejected'}});
    expect(find.text('غير مرتبط'), findsOneWidget);
    expect(_border(tester, EmployeeLinkState.unlinked), EmployeeLinkBadge.unlinkedColor);
    expect(find.textContaining('رفض'), findsNothing);
    expect(find.text('ربط الموظف'), findsOneWidget);
  });
}
