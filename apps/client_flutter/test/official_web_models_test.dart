import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_web_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('OfficialUiExpectation', () {
    const OfficialUiExpectation base = OfficialUiExpectation(
      accountId: 'acc-1',
      aiId: 'ai-1',
      aiName: ' 鲸言助手 ',
      authGeneration: 2,
      runtimeGeneration: 7,
      sessionId: 'sess-1',
      sessionGeneration: 3,
      expectedBoundary: 4,
      requestId: 'req-1',
      pageGeneration: 2,
    );

    test('displayAiName trims and never falls back to the preset name', () {
      expect(base.displayAiName, '鲸言助手');
      expect(
        const OfficialUiExpectation(
          accountId: 'a',
          aiId: 'i',
          aiName: '   ',
        ).displayAiName,
        'AI',
      );
      expect(base.displayAiName, isNot(OfficialUiExpectation.defaultPresetId));
    });

    test('routeTarget only tells the runtime that a target exists', () {
      expect(base.routeTarget, 'session:sess-1');
      expect(base.copyWith(clearSession: true).routeTarget, isNull);
    });

    test('sameIdentity / sameTarget compare the right fields', () {
      final OfficialUiExpectation sameIdentityOtherTarget =
          OfficialUiExpectation(
            accountId: base.accountId,
            aiId: base.aiId,
            aiName: '另一个名字',
            authGeneration: base.authGeneration,
            runtimeGeneration: base.runtimeGeneration,
            sessionId: 'sess-2',
            sessionGeneration: 9,
            expectedBoundary: 0,
            requestId: base.requestId,
            pageGeneration: base.pageGeneration,
          );
      expect(base.sameIdentity(sameIdentityOtherTarget), isTrue);
      expect(base.sameTarget(sameIdentityOtherTarget), isFalse);

      final OfficialUiExpectation otherIdentity = OfficialUiExpectation(
        accountId: base.accountId,
        aiId: base.aiId,
        aiName: base.aiName,
        authGeneration: 3,
        runtimeGeneration: base.runtimeGeneration,
        sessionId: base.sessionId,
        sessionGeneration: base.sessionGeneration,
        expectedBoundary: base.expectedBoundary,
        requestId: base.requestId,
        pageGeneration: base.pageGeneration,
      );
      expect(base.sameIdentity(otherIdentity), isFalse);
      expect(base.sameTarget(otherIdentity), isTrue);
    });

    test('withLocateRequest bumps request/page and binds runtime generation', () {
      final OfficialUiExpectation next = base.withLocateRequest(
        requestId: 'req-9',
        pageGeneration: 5,
        runtimeGeneration: 11,
      );
      expect(next.requestId, 'req-9');
      expect(next.pageGeneration, 5);
      expect(next.runtimeGeneration, 11);
      expect(next.sameIdentity(base), isTrue);
      expect(next.sameTarget(base), isTrue);
      // Without an explicit runtime generation the previous binding is kept.
      final OfficialUiExpectation kept = base.withLocateRequest(
        requestId: 'req-10',
        pageGeneration: 6,
      );
      expect(kept.runtimeGeneration, 7);
    });

    test('pinnedToObservation fixes session, generation and boundary', () {
      const OfficialUiObservation obs = OfficialUiObservation(
        requestId: 'req-1',
        pageGeneration: 2,
        actualSessionId: 'sess-9',
        sessionGeneration: 5,
        workspaceReady: true,
        historyReady: true,
        observedBoundary: 9,
      );
      final OfficialUiExpectation pinned = base.pinnedToObservation(obs);
      expect(pinned.sessionId, 'sess-9');
      expect(pinned.sessionGeneration, 5);
      expect(pinned.expectedBoundary, 9);
      expect(pinned.requestId, base.requestId);
      expect(pinned.pageGeneration, base.pageGeneration);
      expect(pinned.runtimeGeneration, base.runtimeGeneration);
      expect(pinned.sameIdentity(base), isTrue);

      // A lower observed boundary never lowers the expectation.
      final OfficialUiExpectation low = base.pinnedToObservation(
        const OfficialUiObservation(
          requestId: 'req-1',
          pageGeneration: 2,
          actualSessionId: 'sess-9',
          sessionGeneration: 5,
          workspaceReady: true,
          historyReady: true,
          observedBoundary: 1,
        ),
      );
      expect(low.expectedBoundary, 4);
      // Missing actual session: nothing to pin.
      expect(
        identical(
          base.pinnedToObservation(
            const OfficialUiObservation(
              requestId: 'req-1',
              pageGeneration: 2,
              workspaceReady: true,
              historyReady: true,
            ),
          ),
          base,
        ),
        isTrue,
      );
    });
  });

  group('OfficialUiExpectation G3a persona/binding identity', () {
    const OfficialUiExpectation placeholder = OfficialUiExpectation(
      accountId: 'owner-1',
      aiId: 'profile-a',
      aiName: '小鲸',
      authGeneration: 2,
    );

    OfficialUiExpectation bound({int personaVersion = 3, String digest = 'd0'}) =>
        OfficialUiExpectation(
          accountId: placeholder.accountId,
          aiId: placeholder.aiId,
          aiName: placeholder.aiName,
          authGeneration: placeholder.authGeneration,
          personaVersion: personaVersion,
          bindingDigest: digest,
        );

    test('defaults stay null so the placeholder identity is unchanged', () {
      expect(placeholder.personaVersion, isNull);
      expect(placeholder.bindingDigest, isNull);
      expect(placeholder.sameIdentity(bound()), isFalse);
      // An expectation with only the new fields differs from the placeholder.
      expect(placeholder == bound(), isFalse);
    });

    test('sameIdentity includes personaVersion and bindingDigest', () {
      final a = bound();
      expect(a.sameIdentity(bound()), isTrue);
      expect(a.sameIdentity(bound(personaVersion: 4)), isFalse);
      expect(a.sameIdentity(bound(digest: 'd1')), isFalse);
      expect(a == bound(), isTrue);
      expect(a.hashCode, bound().hashCode);
      expect(a == bound(personaVersion: 4), isFalse);
      expect(a == bound(digest: 'd1'), isFalse);
      // Generation / account / AI still dominate as before.
      expect(
        a.sameIdentity(
          OfficialUiExpectation(
            accountId: placeholder.accountId,
            aiId: placeholder.aiId,
            aiName: placeholder.aiName,
            authGeneration: placeholder.authGeneration + 1,
            personaVersion: 3,
            bindingDigest: 'd0',
          ),
        ),
        isFalse,
      );
    });

    test('copyWith, withLocateRequest and pinnedToObservation preserve the new fields', () {
      final a = bound();
      expect(a.copyWith().personaVersion, 3);
      expect(a.copyWith().bindingDigest, 'd0');
      final located = a.withLocateRequest(
        requestId: 'r-9',
        pageGeneration: 2,
        runtimeGeneration: 11,
      );
      expect(located.personaVersion, 3);
      expect(located.bindingDigest, 'd0');
      expect(located.runtimeGeneration, 11);
      expect(located.sameIdentity(a), isTrue);
      final pinned = a.pinnedToObservation(
        const OfficialUiObservation(
          requestId: 'r-1',
          pageGeneration: 1,
          actualSessionId: 'sess-9',
          sessionGeneration: 5,
          observedBoundary: 9,
        ),
      );
      expect(pinned.personaVersion, 3);
      expect(pinned.bindingDigest, 'd0');
      expect(pinned.sessionId, 'sess-9');
      expect(pinned.expectedBoundary, 9);
      expect(pinned.sameIdentity(a), isTrue);
      expect(a.toString(), contains('persona: 3'));
      expect(a.toString(), contains('binding: d0'));
    });
  });

  group('OfficialUiObservation.fromJson', () {
    test('parses all evidence fields', () {
      final OfficialUiObservation obs = OfficialUiObservation.fromJson(
        <String, Object?>{
          'requestId': ' req-1 ',
          'pageGeneration': 2,
          'actualSessionId': ' sess-1 ',
          'sessionGeneration': 3,
          'workspaceReady': true,
          'historyReady': true,
          'observedBoundary': 6,
          'additiveField': 'ignored',
        },
      );
      expect(obs.requestId, 'req-1');
      expect(obs.pageGeneration, 2);
      expect(obs.actualSessionId, 'sess-1');
      expect(obs.sessionGeneration, 3);
      expect(obs.workspaceReady, isTrue);
      expect(obs.historyReady, isTrue);
      expect(obs.observedBoundary, 6);
    });

    test('missing / blank fields stay absent and readiness flags default off', () {
      final OfficialUiObservation obs = OfficialUiObservation.fromJson(
        <String, Object?>{'actualSessionId': '   ', 'requestId': ''},
      );
      expect(obs.requestId, isNull);
      expect(obs.pageGeneration, isNull);
      expect(obs.actualSessionId, isNull);
      expect(obs.sessionGeneration, isNull);
      expect(obs.workspaceReady, isFalse);
      expect(obs.historyReady, isFalse);
      expect(obs.observedBoundary, 0);
    });

    test('wrong types throw FormatException', () {
      expect(
        () => OfficialUiObservation.fromJson(<String, Object?>{
          'requestId': 1,
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialUiObservation.fromJson(<String, Object?>{
          'pageGeneration': '2',
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialUiObservation.fromJson(<String, Object?>{
          'workspaceReady': 'yes',
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialUiObservation.fromJson(<String, Object?>{
          'historyReady': 1,
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialUiObservation.fromJson(<String, Object?>{
          'observedBoundary': 1.5,
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialUiObservation.fromJson(<String, Object?>{
          'sessionGeneration': true,
        }),
        throwsFormatException,
      );
    });
  });

  group('evaluateOfficialUiReadiness', () {
    const OfficialUiExpectation expectation = OfficialUiExpectation(
      accountId: 'acc-1',
      aiId: 'ai-1',
      aiName: '助手',
      sessionId: 'sess-1',
      sessionGeneration: 3,
      expectedBoundary: 4,
      requestId: 'req-1',
      pageGeneration: 2,
    );

    OfficialUiObservation obs({
      String? requestId = 'req-1',
      int? pageGeneration = 2,
      String? actualSessionId = 'sess-1',
      int? sessionGeneration = 3,
      bool workspaceReady = true,
      bool historyReady = true,
      int observedBoundary = 4,
    }) => OfficialUiObservation(
      requestId: requestId,
      pageGeneration: pageGeneration,
      actualSessionId: actualSessionId,
      sessionGeneration: sessionGeneration,
      workspaceReady: workspaceReady,
      historyReady: historyReady,
      observedBoundary: observedBoundary,
    );

    test('ready only when every target/workspace/history/boundary fact matches', () {
      final OfficialUiReadinessResult result = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(),
      );
      expect(result.status, OfficialUiReadinessStatus.ready);
      expect(result.ready, isTrue);
      expect(result.reason, OfficialUiMismatchReason.none);
      // A larger boundary also covers the expectation.
      expect(
        evaluateOfficialUiReadiness(
          expectation: expectation,
          observation: obs(observedBoundary: 9),
        ).ready,
        isTrue,
      );
    });

    test('callbacks from an older request or page are stale, not failures', () {
      for (final ({String? requestId, int? pageGeneration}) stale
          in <({String? requestId, int? pageGeneration})>[
            (requestId: 'req-0', pageGeneration: 2),
            (requestId: 'req-1', pageGeneration: 1),
            (requestId: null, pageGeneration: 2),
            (requestId: 'req-1', pageGeneration: null),
          ]) {
        final OfficialUiReadinessResult result = evaluateOfficialUiReadiness(
          expectation: expectation,
          observation: obs(
            requestId: stale.requestId,
            pageGeneration: stale.pageGeneration,
            actualSessionId: 'other',
            workspaceReady: false,
            historyReady: false,
            observedBoundary: 0,
          ),
        );
        expect(result.status, OfficialUiReadinessStatus.stale);
        expect(result.reason, OfficialUiMismatchReason.staleCallback);
      }
    });

    test('missing target is pending; a different target is a mismatch', () {
      final OfficialUiReadinessResult missing = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(actualSessionId: null),
      );
      expect(missing.status, OfficialUiReadinessStatus.pending);
      expect(missing.reason, OfficialUiMismatchReason.targetMissing);

      final OfficialUiReadinessResult wrong = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(actualSessionId: 'sess-other'),
      );
      expect(wrong.status, OfficialUiReadinessStatus.mismatch);
      expect(wrong.reason, OfficialUiMismatchReason.sessionMismatch);
    });

    test('unpinned home expectation accepts whichever session is shown', () {
      const OfficialUiExpectation home = OfficialUiExpectation(
        accountId: 'acc-1',
        aiId: 'ai-1',
        aiName: '助手',
        requestId: 'req-1',
        pageGeneration: 2,
      );
      expect(
        evaluateOfficialUiReadiness(
          expectation: home,
          observation: obs(actualSessionId: 'sess-any', sessionGeneration: null),
        ).ready,
        isTrue,
      );
      expect(
        evaluateOfficialUiReadiness(
          expectation: home,
          observation: obs(actualSessionId: null, sessionGeneration: null),
        ).ready,
        isTrue,
      );
    });

    test('session generation must match when the expectation pins one', () {
      final OfficialUiReadinessResult unknown = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(sessionGeneration: null),
      );
      expect(unknown.status, OfficialUiReadinessStatus.pending);
      expect(unknown.reason, OfficialUiMismatchReason.workspaceNotReady);

      final OfficialUiReadinessResult wrong = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(sessionGeneration: 2),
      );
      expect(wrong.status, OfficialUiReadinessStatus.mismatch);
      expect(wrong.reason, OfficialUiMismatchReason.sessionGenerationMismatch);

      // A pinned target without an expected generation does not need one.
      const OfficialUiExpectation noGeneration = OfficialUiExpectation(
        accountId: 'acc-1',
        aiId: 'ai-1',
        aiName: '助手',
        sessionId: 'sess-1',
        expectedBoundary: 4,
        requestId: 'req-1',
        pageGeneration: 2,
      );
      expect(
        evaluateOfficialUiReadiness(
          expectation: noGeneration,
          observation: obs(sessionGeneration: null),
        ).ready,
        isTrue,
      );
    });

    test('workspace / history readiness keep the mask up', () {
      final OfficialUiReadinessResult workspace = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(workspaceReady: false),
      );
      expect(workspace.status, OfficialUiReadinessStatus.pending);
      expect(workspace.reason, OfficialUiMismatchReason.workspaceNotReady);

      final OfficialUiReadinessResult history = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(historyReady: false),
      );
      expect(history.status, OfficialUiReadinessStatus.pending);
      expect(history.reason, OfficialUiMismatchReason.historyNotReady);
    });

    test('insufficient observed boundary is a mismatch', () {
      final OfficialUiReadinessResult result = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(observedBoundary: 3),
      );
      expect(result.status, OfficialUiReadinessStatus.mismatch);
      expect(result.reason, OfficialUiMismatchReason.historyBoundaryMismatch);
    });

    test('a contradiction wins over pending evidence', () {
      final OfficialUiReadinessResult result = evaluateOfficialUiReadiness(
        expectation: expectation,
        observation: obs(
          actualSessionId: 'sess-other',
          workspaceReady: false,
          historyReady: false,
        ),
      );
      expect(result.status, OfficialUiReadinessStatus.mismatch);
      expect(result.reason, OfficialUiMismatchReason.sessionMismatch);
    });

    test('re-entry pinning rejects an older session, generation or boundary', () {
      final OfficialUiObservation readyObs = obs(
        actualSessionId: 'sess-9',
        sessionGeneration: 6,
        observedBoundary: 8,
      );
      final OfficialUiExpectation pinned = expectation
          .pinnedToObservation(readyObs)
          .withLocateRequest(requestId: 'req-2', pageGeneration: 3)
          .copyWith(runtimeGeneration: 7);
      expect(pinned.sessionId, 'sess-9');
      expect(pinned.sessionGeneration, 6);
      expect(pinned.expectedBoundary, 8);

      final OfficialUiObservation reentry = OfficialUiObservation(
        requestId: 'req-2',
        pageGeneration: 3,
        actualSessionId: 'sess-9',
        sessionGeneration: 6,
        workspaceReady: true,
        historyReady: true,
        observedBoundary: 8,
      );
      expect(
        evaluateOfficialUiReadiness(
          expectation: pinned,
          observation: reentry,
        ).ready,
        isTrue,
      );

      final OfficialUiReadinessResult oldSession = evaluateOfficialUiReadiness(
        expectation: pinned,
        observation: OfficialUiObservation(
          requestId: 'req-2',
          pageGeneration: 3,
          actualSessionId: 'sess-old',
          sessionGeneration: 6,
          workspaceReady: true,
          historyReady: true,
          observedBoundary: 8,
        ),
      );
      expect(oldSession.status, OfficialUiReadinessStatus.mismatch);
      expect(oldSession.reason, OfficialUiMismatchReason.sessionMismatch);

      final OfficialUiReadinessResult oldGeneration =
          evaluateOfficialUiReadiness(
            expectation: pinned,
            observation: OfficialUiObservation(
              requestId: 'req-2',
              pageGeneration: 3,
              actualSessionId: 'sess-9',
              sessionGeneration: 5,
              workspaceReady: true,
              historyReady: true,
              observedBoundary: 8,
            ),
          );
      expect(oldGeneration.status, OfficialUiReadinessStatus.mismatch);
      expect(
        oldGeneration.reason,
        OfficialUiMismatchReason.sessionGenerationMismatch,
      );

      final OfficialUiReadinessResult oldBoundary = evaluateOfficialUiReadiness(
        expectation: pinned,
        observation: OfficialUiObservation(
          requestId: 'req-2',
          pageGeneration: 3,
          actualSessionId: 'sess-9',
          sessionGeneration: 6,
          workspaceReady: true,
          historyReady: true,
          observedBoundary: 7,
        ),
      );
      expect(oldBoundary.status, OfficialUiReadinessStatus.mismatch);
      expect(
        oldBoundary.reason,
        OfficialUiMismatchReason.historyBoundaryMismatch,
      );
    });
  });

  group('OfficialUiUrl', () {
    test('root keeps the dynamic loopback origin and drops path/query/fragment', () {
      final Uri root = OfficialUiUrl.root(
        'http://127.0.0.1:43210/some/path?x=1#frag',
      );
      expect(root.toString(), 'http://127.0.0.1:43210/');
      expect(
        OfficialUiUrl.root('https://localhost:8443/').toString(),
        'https://localhost:8443/',
      );
    });

    test('root rejects non-loopback, credentials and non-http base URLs', () {
      for (final String bad in <String>[
        'http://example.com:43210',
        'http://10.0.0.5:43210',
        'http://user:pw@127.0.0.1:43210',
        'file:///tmp/index.html',
        'javascript:alert(1)',
        'ftp://127.0.0.1:21',
        'not a url',
        '',
      ]) {
        expect(
          () => OfficialUiUrl.root(bad),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test('launchUri appends the in-memory launch token to the root page', () {
      final Uri launch = OfficialUiUrl.launchUri(
        'http://127.0.0.1:51234',
        ' tok-secret ',
      );
      expect(
        launch.toString(),
        'http://127.0.0.1:51234/?token=tok-secret',
      );
      expect(launch.path, '/');
      expect(launch.queryParameters, <String, String>{'token': 'tok-secret'});
      expect(() => OfficialUiUrl.launchUri('http://127.0.0.1:1', '  '),
          throwsFormatException);
    });

    test('same-origin compares scheme, host (case-insensitive) and effective port', () {
      final Uri origin = Uri.parse('http://127.0.0.1:43210/');
      expect(OfficialUiUrl.isSameOrigin(origin, Uri.parse('http://127.0.0.1:43210/a/b?x=1')), isTrue);
      expect(OfficialUiUrl.isSameOrigin(origin, Uri.parse('http://localhost:43210/')), isFalse);
      expect(OfficialUiUrl.isSameOrigin(origin, Uri.parse('http://127.0.0.1:43211/')), isFalse);
      expect(OfficialUiUrl.isSameOrigin(origin, Uri.parse('https://127.0.0.1:43210/')), isFalse);
      expect(OfficialUiUrl.isSameOrigin(origin, Uri.parse('http://127.0.0.1/')), isFalse);
      expect(
        OfficialUiUrl.isSameOrigin(
          Uri.parse('http://127.0.0.1/'),
          Uri.parse('http://127.0.0.1:80/'),
        ),
        isTrue,
      );
    });

    test('navigation allows only same-origin loopback http(s)', () {
      final Uri origin = Uri.parse('http://127.0.0.1:43210/');
      expect(
        OfficialUiUrl.isAllowedNavigation(
          origin,
          Uri.parse('http://127.0.0.1:43210/sessions/abc?tab=1#bottom'),
        ),
        isTrue,
      );
      for (final String bad in <String>[
        'https://example.com/',
        'http://example.com:43210/',
        'http://127.0.0.1:43211/',
        'http://user:pw@127.0.0.1:43210/',
        'file:///data/local/tmp/x.html',
        'javascript:alert(1)',
        'data:text/html,hi',
        'intent://scan/#Intent;scheme=zxing;end',
        'about:blank',
      ]) {
        expect(
          OfficialUiUrl.isAllowedNavigation(origin, Uri.parse(bad)),
          isFalse,
          reason: bad,
        );
      }
    });

    test('token detection and removal keep other parameters', () {
      final Uri withToken = Uri.parse(
        'http://127.0.0.1:43210/?tab=chat&token=tok-secret&lang=zh#m1',
      );
      expect(OfficialUiUrl.carriesLaunchToken(withToken), isTrue);
      final Uri cleaned = OfficialUiUrl.withoutLaunchToken(withToken);
      expect(OfficialUiUrl.carriesLaunchToken(cleaned), isFalse);
      expect(cleaned.queryParameters['tab'], 'chat');
      expect(cleaned.fragment, 'm1');
      expect(cleaned.path, '/');

      final Uri onlyToken = Uri.parse('http://127.0.0.1:43210/?token=abc');
      expect(OfficialUiUrl.withoutLaunchToken(onlyToken).hasQuery, isFalse);

      final Uri noToken = Uri.parse('http://127.0.0.1:43210/?tab=chat');
      expect(OfficialUiUrl.carriesLaunchToken(noToken), isFalse);
      expect(identical(OfficialUiUrl.withoutLaunchToken(noToken), noToken), isTrue);
    });

    test('redact never echoes path, query, token, fragment or credentials', () {
      const String raw =
          'http://user:pw@127.0.0.1:43210/sessions/secret-session?token=launch-secret#frag';
      final String redacted = OfficialUiUrl.redactRaw(raw);
      expect(redacted, 'http://127.0.0.1:43210/');
      for (final String secret in <String>[
        'launch-secret',
        'secret-session',
        'user',
        'pw',
        'frag',
        '?',
        '#',
      ]) {
        expect(redacted.contains(secret), isFalse, reason: secret);
      }
      expect(OfficialUiUrl.redactRaw('not a url'), '(blocked)');
      expect(OfficialUiUrl.redactRaw('javascript:alert(1)'), '(blocked)');
    });
  });

  group('decodeOfficialWebMessage', () {
    test('JingyuOfficialWebState carries state / openResult / capabilities maps', () {
      final OfficialWebPageMessage? state = decodeOfficialWebMessage(
        'JingyuOfficialWebState',
        jsonEncode(<String, Object?>{
          'kind': 'state',
          'requestId': 'req-1',
          'pageGeneration': 2,
          'actualSessionId': 'sess-1',
          'workspaceReady': true,
          'historyReady': true,
          'observedBoundary': 3,
        }),
      );
      expect(state, isA<OfficialWebBridgeMessage>());
      final OfficialWebBridgeMessage bridge = state! as OfficialWebBridgeMessage;
      expect(bridge.kind, 'state');
      final OfficialUiObservation obs = OfficialUiObservation.fromJson(
        bridge.payload,
      );
      expect(obs.requestId, 'req-1');
      expect(obs.actualSessionId, 'sess-1');
      expect(obs.observedBoundary, 3);

      final OfficialWebPageMessage? open = decodeOfficialWebMessage(
        'JingyuOfficialWebState',
        jsonEncode(<String, Object?>{
          'kind': 'openResult',
          'requestId': 'req-1',
          'ok': false,
          'step': 'session',
          'via': 'openSession',
        }),
      );
      expect(open, isA<OfficialWebBridgeMessage>());
      expect((open! as OfficialWebBridgeMessage).payload['ok'], isFalse);

      final OfficialWebPageMessage? caps = decodeOfficialWebMessage(
        'JingyuOfficialWebState',
        jsonEncode(<String, Object?>{
          'kind': 'capabilities',
          'openSession': true,
          'goBridge': false,
        }),
      );
      expect(caps, isA<OfficialWebBridgeMessage>());
    });

    test('the old JingyuOfficialWeb channel is no longer accepted', () {
      expect(
        decodeOfficialWebMessage(
          'JingyuOfficialWeb',
          jsonEncode(<String, Object?>{'kind': 'state'}),
        ),
        isNull,
      );
    });

    test('DshAppOpen requires a boolean ok and keeps an optional step', () {
      final OfficialWebPageMessage? ok = decodeOfficialWebMessage(
        'DshAppOpen',
        jsonEncode(<String, Object?>{'ok': true}),
      );
      expect(ok, isA<OfficialWebGoOpenResult>());
      final OfficialWebGoOpenResult okResult = ok! as OfficialWebGoOpenResult;
      expect(okResult.ok, isTrue);
      expect(okResult.step, isNull);

      final OfficialWebPageMessage? failed = decodeOfficialWebMessage(
        'DshAppOpen',
        jsonEncode(<String, Object?>{'ok': false, 'step': 'session'}),
      );
      final OfficialWebGoOpenResult failedResult =
          failed! as OfficialWebGoOpenResult;
      expect(failedResult.ok, isFalse);
      expect(failedResult.step, 'session');

      expect(
        decodeOfficialWebMessage(
          'DshAppOpen',
          jsonEncode(<String, Object?>{'step': 'session'}),
        ),
        isNull,
      );
      expect(
        decodeOfficialWebMessage(
          'DshAppOpen',
          jsonEncode(<String, Object?>{'ok': 'yes'}),
        ),
        isNull,
      );
    });

    test('DshAppState decodes the current session or null', () {
      final OfficialWebPageMessage? state = decodeOfficialWebMessage(
        'DshAppState',
        jsonEncode(<String, Object?>{'session': ' sess-1 '}),
      );
      expect(state, isA<OfficialWebGoSessionState>());
      expect((state! as OfficialWebGoSessionState).sessionId, 'sess-1');

      final OfficialWebPageMessage? cleared = decodeOfficialWebMessage(
        'DshAppState',
        jsonEncode(<String, Object?>{'session': '   '}),
      );
      expect((cleared! as OfficialWebGoSessionState).sessionId, isNull);      expect(
        decodeOfficialWebMessage(
          'DshAppState',
          jsonEncode(<String, Object?>{'session': 7}),
        ),
        isNull,
      );
    });

    test('malformed or non-object payloads are rejected, never trusted', () {
      for (final String raw in <String>[
        'not json',
        '[]',
        '"text"',
        '42',
        'null',
      ]) {
        expect(
          decodeOfficialWebMessage('JingyuOfficialWebState', raw),
          isNull,
          reason: raw,
        );
        expect(decodeOfficialWebMessage('DshAppOpen', raw), isNull);
        expect(decodeOfficialWebMessage('DshAppState', raw), isNull);
      }
      expect(decodeOfficialWebMessage('Unknown', '{}'), isNull);
    });
  });
}
