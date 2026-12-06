import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

const _me = Principal(accountId: 'me', deviceId: 'd1');
const _friend = 'friend';

void main() {
  late FakeClock clock;
  late FakeVisitAccessPolicy policy;
  late InMemoryPresenceService presence;
  late WorldJourneyService journeys;
  late WorldModule module;
  late Router router;

  setUp(() {
    clock = FakeClock(DateTime.utc(2026, 12, 6, 6));
    policy = FakeVisitAccessPolicy();
    presence = InMemoryPresenceService(clock: clock, policy: policy);
    journeys = WorldJourneyService(presence: presence, clock: clock);
    module = WorldModule(presence: presence, journeys: journeys, clock: clock);
    router = Router();
    module.mount(router);
  });

  Future<HostResponse> call(
    String method,
    String path, {
    Principal? principal,
    Object? body,
  }) async {
    final match = router.match(method, path);
    expect(match, isNotNull, reason: '$method $path must be mounted');
    return match!.handler(
      HostRequest(
        method: method,
        path: path,
        principal: principal,
        body: body,
        pathParams: match.pathParams,
      ),
    );
  }

  Future<Map<String, Object?>> startJourney({
    String resident = 'me',
    String host = _friend,
    String location = 'yard',
    String? invitationToken,
    Object? graph,
  }) async {
    final response = await call(
      'POST',
      Routes.worldJourneys,
      principal: Principal(accountId: resident, deviceId: 'device-$resident'),
      body: {
        'hostOwnerId': host,
        'location': location,
        'invitationToken': ?invitationToken,
        'graph': graph ?? _graphJson(resident: resident, host: host),
      },
    );
    expect(response.status, 200, reason: response.encodeBody());
    return (response.json! as Map).cast<String, Object?>();
  }

  Future<void> ticks(int count) async {
    for (var i = 0; i < count; i++) {
      clock.advance(const Duration(milliseconds: 250));
      await journeys.tick();
    }
  }

  test('accepts the Flutter two-villa endpoint graph', () async {
    final response = await call(
      'POST',
      Routes.worldJourneys,
      principal: _me,
      body: {
        'hostOwnerId': _friend,
        'location': 'yard',
        'graph': {
          'nodes': [
            {'id': 'home:me', 'spaceId': 'me', 'x': 0, 'y': 0, 'z': 0.5},
            {'id': 'gate:me', 'spaceId': 'me', 'x': 0, 'y': 0, 'z': -7},
            {
              'id': 'street-gate:me',
              'spaceId': 'street',
              'x': 0,
              'y': 0,
              'z': 5,
            },
            {
              'id': 'street-cross:0',
              'spaceId': 'street',
              'x': 0,
              'y': 0,
              'z': 0,
            },
            {
              'id': 'street-gate:friend',
              'spaceId': 'street',
              'x': 0,
              'y': 0,
              'z': -5,
            },
            {'id': 'gate:friend', 'spaceId': _friend, 'x': 0, 'y': 0, 'z': -7},
            {'id': 'home:friend', 'spaceId': _friend, 'x': 0, 'y': 0, 'z': 0.5},
            {'id': 'yard:friend', 'spaceId': _friend, 'x': 0, 'y': 0, 'z': -3},
            {'id': 'door:friend', 'spaceId': _friend, 'x': 0, 'y': 0, 'z': 0.5},
          ],
          'edges': [
            {'from': 'home:me', 'to': 'gate:me'},
            {'from': 'gate:me', 'to': 'street-gate:me'},
            {'from': 'street-gate:me', 'to': 'street-cross:0'},
            {'from': 'street-gate:friend', 'to': 'street-cross:0'},
            {'from': 'gate:friend', 'to': 'street-gate:friend'},
            {'from': 'home:friend', 'to': 'yard:friend'},
            {'from': 'yard:friend', 'to': 'door:friend'},
            {'from': 'yard:friend', 'to': 'gate:friend'},
          ],
        },
      },
    );
    expect(response.status, 200, reason: response.encodeBody());
  });

  test(
    'host advances continuous A* positions and creates one visit only at arrival',
    () async {
      policy.befriend('me', _friend);
      await presence.registerResident(
        residentId: _friend,
        homeSpaceId: _friend,
      );

      final started = await startJourney();
      expect(started['residentId'], 'me');
      expect(started['hostOwnerId'], _friend);
      expect(started['status'], 'en_route');
      expect(started.containsKey('visitId'), isFalse);
      expect((await presence.record('me')).value.position.x, 0);
      expect(await presence.activeVisits(_friend), isEmpty);

      await ticks(1);
      var record = (await presence.record('me')).value;
      expect(record.position.x, closeTo(1, 1e-9));
      expect(record.motion, PresenceMotion.walk);
      expect(record.spaceId, 'me');
      expect(await presence.activeVisits(_friend), isEmpty);

      await ticks(4);
      record = (await presence.record('me')).value;
      expect(record.position.x, closeTo(4, 1e-9));
      expect(record.spaceId, 'street');
      expect(await presence.activeVisits(_friend), isEmpty);

      await ticks(1);
      record = (await presence.record('me')).value;
      expect(record.position.x, closeTo(6, 1e-9));
      expect(record.spaceId, _friend);
      final visits = await presence.activeVisits(_friend);
      expect(visits, hasLength(1));
      expect(visits.single.location, VisitLocation.yard);

      final current = await call(
        'GET',
        Routes.worldJourneyCurrent,
        principal: _me,
      );
      expect(current.status, 200);
      final journey = ((current.json! as Map)['journey'] as Map)
          .cast<String, Object?>();
      expect(journey['journeyId'], started['journeyId']);
      expect(journey['status'], 'arrived');
      expect(journey['visitId'], visits.single.visitId);

      await ticks(4);
      expect(await presence.activeVisits(_friend), hasLength(1));
      expect(
        (await presence.events(
          hostOwnerId: _friend,
        )).where((event) => event.action == PresenceEventAction.visitStarted),
        hasLength(1),
      );
    },
  );

  test(
    'denied arrival walks back over the reverse path without a visit',
    () async {
      await startJourney();
      await ticks(6);

      var record = (await presence.record('me')).value;
      expect(record.spaceId, _friend);
      expect(record.position.x, closeTo(6, 1e-9));
      expect(journeys.current('me')!.status, JourneyStatus.denied);
      expect(await presence.activeVisits(_friend), isEmpty);

      await ticks(1);
      record = (await presence.record('me')).value;
      expect(record.spaceId, 'street');
      expect(record.position.x, closeTo(4, 1e-9));

      await ticks(5);
      record = (await presence.record('me')).value;
      expect(record.spaceId, 'me');
      expect(record.position.x, closeTo(0, 1e-9));
      expect(record.motion, PresenceMotion.idle);
      expect(journeys.current('me')!.status, JourneyStatus.denied);
      expect(journeys.hasActive('me'), isFalse);
      expect(
        (await presence.events(
          hostOwnerId: _friend,
        )).where((event) => event.action == PresenceEventAction.visitNotFriend),
        hasLength(1),
      );
    },
  );

  test('indoor journey uses the invitation only at the door', () async {
    policy.befriend('me', _friend);
    await presence.registerResident(residentId: _friend, homeSpaceId: _friend);
    await startJourney(location: 'indoor');
    await ticks(7);
    expect(await presence.activeVisits(_friend), isEmpty);
    await ticks(1);
    expect(journeys.current('me')!.status, JourneyStatus.denied);

    await ticks(8);
    final token = (await presence.grantInvitation(
      hostOwnerId: _friend,
      visitorId: 'me',
    )).value;
    await startJourney(location: 'indoor', invitationToken: token);
    await ticks(8);
    final visits = await presence.activeVisits(_friend);
    expect(visits, hasLength(1));
    expect(visits.single.location, VisitLocation.indoor);
    expect(journeys.current('me')!.visitId, visits.single.visitId);
  });

  test('routes require authentication and current is caller scoped', () async {
    final anonymousPost = await call(
      'POST',
      Routes.worldJourneys,
      body: {'hostOwnerId': _friend, 'location': 'yard', 'graph': _graphJson()},
    );
    expect(anonymousPost.status, 401);
    expect((await call('GET', Routes.worldJourneyCurrent)).status, 401);
    expect(
      ((await call('GET', Routes.worldJourneyCurrent, principal: _me)).json!
          as Map)['journey'],
      isNull,
    );

    await startJourney();
    expect(
      ((await call(
            'GET',
            Routes.worldJourneyCurrent,
            principal: const Principal(accountId: 'other', deviceId: 'd2'),
          )).json!
          as Map)['journey'],
      isNull,
    );
  });

  test(
    'rejects routes that enter host home or door before a yard arrival',
    () async {
      for (final intermediate in ['home', 'door']) {
        final response = await call(
          'POST',
          Routes.worldJourneys,
          principal: _me,
          body: {
            'hostOwnerId': _friend,
            'location': 'yard',
            'graph': {
              'nodes': [
                {'id': 'home:me', 'spaceId': 'me', 'x': 0, 'y': 0, 'z': 0},
                {
                  'id': '$intermediate:friend',
                  'spaceId': _friend,
                  'x': 1,
                  'y': 0,
                  'z': 0,
                },
                {
                  'id': 'yard:friend',
                  'spaceId': _friend,
                  'x': 2,
                  'y': 0,
                  'z': 0,
                },
              ],
              'edges': [
                {'from': 'home:me', 'to': '$intermediate:friend'},
                {'from': '$intermediate:friend', 'to': 'yard:friend'},
              ],
            },
          },
        );
        expect(
          response.status,
          400,
          reason: '$intermediate must not be an intermediate host region',
        );
      }
    },
  );

  test(
    'rejects malformed, oversized, non-finite and foreign-node graphs',
    () async {
      final invalid = <Object?>[
        null,
        {'nodes': <Object?>[], 'edges': <Object?>[]},
        {
          'nodes': [
            {'id': 'home:other', 'spaceId': 'other', 'x': 0, 'y': 0, 'z': 0},
            {'id': 'yard:friend', 'spaceId': 'friend', 'x': 1, 'y': 0, 'z': 0},
          ],
          'edges': [
            {'from': 'home:other', 'to': 'yard:friend'},
          ],
        },
        {
          'nodes': [
            {'id': 'home:me', 'spaceId': 'me', 'x': 0, 'y': 0, 'z': 0},
            {
              'id': 'yard:friend',
              'spaceId': 'friend',
              'x': double.nan,
              'y': 0,
              'z': 0,
            },
          ],
          'edges': [
            {'from': 'home:me', 'to': 'yard:friend'},
          ],
        },
        {
          'nodes': [
            {'id': 'home:me', 'spaceId': 'friend', 'x': 0, 'y': 0, 'z': 0},
            {'id': 'gate:me', 'spaceId': 'me', 'x': 2, 'y': 0, 'z': 0},
            {'id': 'street:mid', 'spaceId': 'me', 'x': 4, 'y': 0, 'z': 0},
            {'id': 'yard:friend', 'spaceId': 'me', 'x': 6, 'y': 0, 'z': 0},
          ],
          'edges': [
            {'from': 'home:me', 'to': 'gate:me'},
            {'from': 'gate:me', 'to': 'street:mid'},
            {'from': 'street:mid', 'to': 'yard:friend'},
          ],
        },
        {
          'nodes': [
            for (var i = 0; i < 97; i++)
              {'id': 'street:$i', 'spaceId': 'street', 'x': i, 'y': 0, 'z': 0},
          ],
          'edges': <Object?>[],
        },
      ];
      for (final graph in invalid) {
        final response = await call(
          'POST',
          Routes.worldJourneys,
          principal: _me,
          body: {'hostOwnerId': _friend, 'location': 'yard', 'graph': graph},
        );
        expect(response.status, 400, reason: 'graph must be rejected: $graph');
      }
    },
  );

  test(
    'rejects a duplicate active journey for the authenticated resident',
    () async {
      final first = await startJourney();
      final second = await call(
        'POST',
        Routes.worldJourneys,
        principal: _me,
        body: {
          'hostOwnerId': _friend,
          'location': 'yard',
          'graph': _graphJson(),
        },
      );
      expect(second.status, 409);
      expect(journeys.current('me')!.journeyId, first['journeyId']);
    },
  );

  test('stroll gate handoff has no mixed-frame excursion or dwell', () async {
    await journeys.startStroll(residentId: 'me', homeSpaceId: 'me');

    await ticks(7);
    var record = (await presence.record('me')).value;
    expect(record.spaceId, 'me');
    expect(record.position.z, closeTo(-6.5, 1e-9));
    expect(record.motion, PresenceMotion.walk);

    // The next tick crosses the zero-cost shared gate and advances 0.5 m on
    // the public street. There is no 12 m mixed-frame pause.
    await ticks(1);
    record = (await presence.record('me')).value;
    expect(record.spaceId, 'street');
    expect(record.position.x, closeTo(0.5, 1e-9));
    expect(record.position.z, closeTo(5, 1e-9));

    await ticks(6);
    record = (await presence.record('me')).value;
    expect(record.position.x, closeTo(6, 1e-9));
    expect(journeys.current('me')!.status, JourneyStatus.returning);

    await ticks(14);
    record = (await presence.record('me')).value;
    expect(record.spaceId, 'me');
    expect(record.position.z, closeTo(0.5, 1e-9));
    expect(record.motion, PresenceMotion.idle);
    expect(journeys.current('me')!.status, JourneyStatus.completed);
  });

  test('only a matching named gate receives zero handoff cost', () async {
    // gate:me is a different physical point from street-gate:other. It keeps
    // legacy timing and must not jump to the other resident's street gate.
    await startJourney(
      graph: {
        'nodes': [
          {'id': 'home:me', 'spaceId': 'me', 'x': 0, 'y': 0, 'z': 0},
          {'id': 'gate:me', 'spaceId': 'me', 'x': 2, 'y': 0, 'z': 0},
          {
            'id': 'street-gate:other',
            'spaceId': 'street',
            'x': 3,
            'y': 0,
            'z': 0,
          },
          {'id': 'yard:friend', 'spaceId': _friend, 'x': 4, 'y': 0, 'z': 0},
        ],
        'edges': [
          {'from': 'home:me', 'to': 'gate:me'},
          {'from': 'gate:me', 'to': 'street-gate:other'},
          {'from': 'street-gate:other', 'to': 'yard:friend'},
        ],
      },
    );

    await ticks(3);
    final record = (await presence.record('me')).value;
    expect(record.spaceId, 'street');
    expect(record.position.x, closeTo(3, 1e-9));
    expect(journeys.current('me')!.status, JourneyStatus.enRoute);
    expect(await presence.activeVisits(_friend), isEmpty);
  });

  test(
    'offline freezes the route and resume advances one tick without catch-up',
    () async {
      await startJourney();
      await ticks(1);
      final frozen = (await presence.record('me')).value;

      await journeys.setOnline(false);
      clock.advance(const Duration(hours: 2));
      await ticks(5);
      final after = (await presence.record('me')).value;
      expect(after.position.x, frozen.position.x);
      expect(after.spaceId, frozen.spaceId);
      expect(after.updatedAt, frozen.updatedAt);
      expect(journeys.current('me')!.status, JourneyStatus.enRoute);

      await journeys.setOnline(true);
      await ticks(1);
      expect((await presence.record('me')).value.position.x, closeTo(2, 1e-9));
      expect(await presence.activeVisits(_friend), isEmpty);
    },
  );

  test('pre-arrival timeout logs an event and returns home', () async {
    await startJourney(
      graph: {
        'nodes': [
          {'id': 'home:me', 'spaceId': 'me', 'x': 0, 'y': 0, 'z': 0},
          {'id': 'yard:friend', 'spaceId': _friend, 'x': 1000, 'y': 0, 'z': 0},
        ],
        'edges': [
          {'from': 'home:me', 'to': 'yard:friend'},
        ],
      },
    );

    await ticks(481);
    expect(journeys.current('me')!.status, JourneyStatus.timedOut);
    expect(await presence.activeVisits(_friend), isEmpty);
    final events = await presence.events(hostOwnerId: _friend);
    final timeout = events.where(
      (event) => event.action == PresenceEventAction.visitTimeoutHome,
    );
    expect(timeout, hasLength(1));
    expect(timeout.single.visitId, isNull);

    await ticks(480);
    final record = (await presence.record('me')).value;
    expect(record.spaceId, 'me');
    expect(record.position.x, closeTo(0, 1e-9));
    expect(record.motion, PresenceMotion.idle);
    expect(journeys.hasActive('me'), isFalse);
  });
}

Map<String, Object?> _graphJson({
  String resident = 'me',
  String host = _friend,
}) => {
  'nodes': [
    {'id': 'home:$resident', 'spaceId': resident, 'x': 0, 'y': 0, 'z': 0},
    {'id': 'gate:$resident', 'spaceId': resident, 'x': 2, 'y': 0, 'z': 0},
    {'id': 'street:mid', 'spaceId': 'street', 'x': 4, 'y': 0, 'z': 0},
    {'id': 'yard:$host', 'spaceId': host, 'x': 6, 'y': 0, 'z': 0},
    {'id': 'door:$host', 'spaceId': host, 'x': 8, 'y': 0, 'z': 0},
  ],
  'edges': [
    {'from': 'home:$resident', 'to': 'gate:$resident'},
    {'from': 'gate:$resident', 'to': 'street:mid'},
    {'from': 'street:mid', 'to': 'yard:$host'},
    {'from': 'yard:$host', 'to': 'door:$host'},
  ],
};
