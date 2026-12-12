// What a merchant's computer must do, done by the built program itself on
// that Windows: the encrypted store with the real vault, and the app's own
// ledger, sync, backup and printing tests. Test machines only (README.md).
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' show Timeout, group;
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_secure_storage.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../../test/support/personal_ledger_test_support.dart';
import 'suites.dart';

final _file = File(Platform.environment['FYONA_CHECK_FILE'] ??
    '${Platform.environment['PUBLIC']}\\fyona-check.txt');
// The mode, then the log: a packaged app gets no arguments or environment.
late final List<String> _ask = _file.readAsLinesSync();
late final _log = File(_ask[1].trim());
void _say(Object s) => _log.writeAsStringSync('$s\n', mode: FileMode.append, flush: true);

void main() {
  final mode = _ask.first.trim();
  if (mode.startsWith('suite ')) return _suite(mode.substring(6));
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: Scaffold(body: Center(child: Text('FYONA check')))));
  unawaited(_store(mode));
}

void _suite(String name) {
  var ended = false;
  runZoned(
    () {
      installPersonalLedgerForTests();
      // A freshly installed Windows is busy with its own work: time, not rules.
      suites[name]!.forEach((file, run) => group(file, run, timeout: const Timeout.factor(4)));
    },
    zoneSpecification: ZoneSpecification(print: (_, _, _, line) {
      _say(line);
      if (ended || !RegExp(r'(All tests passed!|Some tests failed\.|All tests skipped\.)').hasMatch(line)) return;
      ended = true;
      _say(line.contains('failed') ? 'DONE  failed' : 'DONE  ok');
      Timer(const Duration(milliseconds: 300), () => exit(line.contains('failed') ? 1 : 0));
    }),
  );
}

/// The real places and the real vault, as the app uses them.
Future<void> _store(String mode) async {
  try {
    const account = '8dfa2ad5-66b2-4762-ae97-2f66fd64fd9b';
    const organization = '869f687d-0873-4bfa-b4a4-4ae2ebc45bb5';
    const branch = 'b539002c-6787-4c7a-af95-11ffe0779ade';
    final support = await getApplicationSupportDirectory();
    final root = Directory('${support.path}${Platform.pathSeparator}check_store')
      ..createSync(recursive: true);
    final before = root.listSync().length;
    _say('Windows ${Platform.operatingSystemVersion}');
    _say('store at ${root.path}; files before: $before');
    const keys = SecureDirectoryKeys();
    final workspace = DirectoryWorkspace(
        server: 'http://localhost:18083/api/v1', accountId: account, organizationId: organization);
    final db = await DirectoryDatabase.open(root: root, workspace: workspace, keys: keys);
    final access = BusinessLedgerAccess(
      DirectoryAccess(
        workspace: workspace, branchId: branch, readable: DirectoryPartyKind.values.toSet(),
        writable: DirectoryPartyKind.values.toSet(), financialCutover: true, //
      ),
      BusinessLedgerAction.values.toSet(),
    );
    if (mode == 'write') {
      await db.ledger.createAccount(access,
          commandId: const Uuid().v4(), bankName: 'الصندوق', accountName: 'كاش',
          accountNumber: '1', currency: 'SAR', openingMinor: 12345);
      launchAtStartup.setup(appName: 'FYONA check', appPath: Platform.resolvedExecutable, args: const ['--background']);
      try {
        await launchAtStartup.enable();
      } catch (e) {
        // As in the app (desk_background.dart): the start entry is written
        // first; a profile without Windows' «approved» list answers this.
        _say('start entry: ${'$e'.split('\n').first}');
      }
    }
    final accounts = await db.ledger.accounts(access);
    final sum = accounts.fold<int>(0, (n, a) => n + (a['balance_minor'] as int));
    await db.close();
    final raw = root.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.db')).toList();
    final plain = raw.any((f) => String.fromCharCodes(f.openSync().readSync(15)) == 'SQLite format 3');
    _say('accounts ${accounts.length}, money $sum, encrypted files ${raw.length}, readable without the key: $plain');
    _say('DONE  ok');
    exit(0);
  } catch (e, s) {
    _say('FAIL  $e\n$s\nDONE  failed');
    exit(1);
  }
}
