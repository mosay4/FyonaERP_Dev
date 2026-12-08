import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/background/background_sync.dart';

/// Owner 08-12: the sync runtimes rest while the app is in the background,
/// except inside a background run (network back, app closed).
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(BackgroundSync.closeWindow);

  test('paused app: runtimes rest, a background run wakes them', () {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(BackgroundSync.mayRun, isTrue);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(BackgroundSync.mayRun, isFalse);
    var woken = 0;
    void listener() => woken++;
    BackgroundSync.wake.addListener(listener);
    BackgroundSync.openWindow(const Duration(minutes: 1));
    expect(woken, 1);
    expect(BackgroundSync.mayRun, isTrue);
    BackgroundSync.closeWindow();
    expect(BackgroundSync.mayRun, isFalse);
    BackgroundSync.wake.removeListener(listener);
  });

  test('scheduling before init is a no-op (tests, desktop)', () async {
    await BackgroundSync.request();
    await BackgroundSync.leavingApp();
  });
}
