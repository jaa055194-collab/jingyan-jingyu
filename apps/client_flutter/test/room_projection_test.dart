import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';

void main() {
  test('stationary indoor reference changes the full home-presence frame', () {
    final host = Street3DHostMessages();
    Map frame(Object? model) {
      final record = WorldPresenceRecord.fromJson({
        'residentId': 'alice',
        'spaceId': 'home',
        'motion': 'idle',
        'position': {'x': 1, 'y': 0, 'z': 1},
        'updatedAt': '2026-12-21T00:00:00Z',
        'publicVrm': ?model,
      });
      final json = host.homePresence(1, [
        Street3DResident(record: record, role: Street3DRole.friend),
      ]);
      return jsonDecode(json)['payload']['residents'][0] as Map;
    }

    final ref = {
      'ownerId': 'alice',
      'assetId': 'asset',
      'sha256': 'a' * 64,
      'sizeBytes': 128,
    };
    expect(frame(ref)['publicVrm'], ref);
    expect(frame({...ref, 'ownerId': 'bob'})['publicVrm'], isNull);
    expect(frame(null)['publicVrm'], isNull);
  });
}
