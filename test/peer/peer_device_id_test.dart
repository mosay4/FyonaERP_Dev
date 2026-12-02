import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/personal/data/peer_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('each account on one phone has its own relay id; the old one stays with its owner', () async {
    SharedPreferences.setMockInitialValues({'peer_device_id_v1': 'legacy-id'});
    expect(await PeerStore.deviceId('old-user'), 'legacy-id');
    expect(await PeerStore.deviceId('old-user'), 'legacy-id');
    // the new account first tries it; the relay refuses (owned by old-user)
    expect(await PeerStore.deviceId('new-user'), 'legacy-id');
    final fresh = await PeerStore.renewDeviceId('new-user');
    expect(fresh, isNot('legacy-id'));
    expect(await PeerStore.deviceId('new-user'), fresh);
    expect(await PeerStore.deviceId('old-user'), 'legacy-id');
  });
}
