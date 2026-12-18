// R3/G4b committed-turn driver model/boundary tests: strict decode, additive
// fields, validation and the honest Unavailable driver (no fake success).

import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_turn_driver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

OfficialWritebackArtifact _artifact({int version = 1, int? baseVersion}) =>
    OfficialWritebackArtifact(
      artifactId: 'weekly-report',
      version: version,
      baseVersion: baseVersion,
      name: '周报.rtf',
      mime: 'application/rtf',
      contentBase64: 'aGVsbG8=',
      sha256: 'a' * 64,
      size: 5,
    );

OfficialCommittedTurn _turn() => OfficialCommittedTurn(
  turnKey: 'turn-1',
  question: '帮我写本周周报',
  questionSourceId: 'q-1',
  answer: '周报已生成',
  answerSourceId: 'a-1',
  artifacts: <OfficialWritebackArtifact>[_artifact()],
  boundary: 18,
  occurredAtMs: 1790000000000,
);

void main() {
  test('committed turn JSON round-trips with question/answer/artifacts/boundary and ignores additive fields', () {
    final turn = _turn();
    final json = turn.toJson();
    final decoded = OfficialCommittedTurn.fromJson(json);
    expect(decoded.turnKey, 'turn-1');
    expect(decoded.question, '帮我写本周周报');
    expect(decoded.questionSourceId, 'q-1');
    expect(decoded.answer, '周报已生成');
    expect(decoded.answerSourceId, 'a-1');
    expect(decoded.boundary, 18);
    expect(decoded.occurredAtMs, 1790000000000);
    final artifact = decoded.artifacts.single;
    expect(artifact.artifactId, 'weekly-report');
    expect(artifact.version, 1);
    expect(artifact.contentBase64, 'aGVsbG8=');
    expect(artifact.sha256, 'a' * 64);
    expect(artifact.size, 5);
    expect(decoded.toWritebackTurn().questionStableSourceId, 'q-1');
    expect(decoded.toWritebackTurn().answerStableSourceId, 'a-1');

    // Unknown additive fields at every level are ignored.
    final additive = <String, Object?>{
      ...json,
      'futureField': <String, Object?>{'x': 1},
      'question': <String, Object?>{
        ...(json['question'] as Map).cast<String, Object?>(),
        'futureQuestionField': true,
      },
      'artifacts': <Object?>[
        <String, Object?>{
          ...((json['artifacts'] as List).first as Map)
              .cast<String, Object?>(),
          'futureArtifactField': 'ignored',
        },
      ],
    };
    final decodedAdditive = OfficialCommittedTurn.fromJson(additive);
    expect(decodedAdditive.turnKey, 'turn-1');
    expect(decodedAdditive.artifacts.single.contentBase64, 'aGVsbG8=');
  });

  test('malformed committed turns fail closed', () {
    final json = _turn().toJson();
    Map<String, Object?> clone() =>
        (jsonDecode(jsonEncode(json)) as Map).cast<String, Object?>();

    // Missing / wrong-typed boundary.
    final noBoundary = clone()..remove('boundary');
    expect(
      () => OfficialCommittedTurn.fromJson(noBoundary),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => OfficialCommittedTurn.fromJson(clone()..['boundary'] = '18'),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => OfficialCommittedTurn.fromJson(clone()..['boundary'] = -1),
      throwsA(isA<FormatException>()),
    );
    // Invalid artifact version/baseVersion combination.
    final badArtifact = clone();
    final artifacts = (badArtifact['artifacts'] as List).cast<Object?>();
    artifacts[0] = <String, Object?>{
      ...(artifacts[0] as Map).cast<String, Object?>(),
      'version': 2,
    };
    expect(
      () => OfficialCommittedTurn.fromJson(badArtifact),
      throwsA(isA<FormatException>()),
    );
    // Empty turn (no question/answer/artifact) has nothing to write back.
    expect(
      () => OfficialCommittedTurn.fromJson(<String, Object?>{
        'turnKey': 'turn-empty',
        'boundary': 1,
      }),
      throwsA(isA<FormatException>()),
    );
    // Wrong-typed question / artifact list.
    expect(
      () => OfficialCommittedTurn.fromJson(clone()..['question'] = 'text'),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => OfficialCommittedTurn.fromJson(clone()..['artifacts'] = 'none'),
      throwsA(isA<FormatException>()),
    );
    // Constructor validation is explicit too.
    expect(
      () => const OfficialCommittedTurn(
        turnKey: 'turn-x',
        answer: 'x',
        boundary: -1,
      ).validate(),
      throwsA(isA<FormatException>()),
    );
  });

  test('readback / ack / submit models decode strictly', () {
    final readback = OfficialTurnReadback.fromJson(<String, Object?>{
      'turns': <Object?>[_turn().toJson()],
      'complete': false,
      'future': 'ignored',
    });
    expect(readback.turns, hasLength(1));
    expect(readback.turnFor('turn-1')!.boundary, 18);
    expect(readback.complete, isFalse);
    expect(readback.errorCode, isNull);
    expect(
      () => OfficialTurnReadback.fromJson(<String, Object?>{'turns': 'nope'}),
      throwsA(isA<FormatException>()),
    );
  });

  test('UnavailableOfficialTurnDriver fails honestly: reads/ack report runtime_unavailable, submitUserTurn is unsupported', () async {
    const driver = UnavailableOfficialTurnDriver();
    final read = await driver.readCommittedTurns(
      account: 'owner-1',
      sessionId: 'dsh-1',
      authGeneration: 1,
      sessionGeneration: 1,
    );
    expect(read.turns, isEmpty);
    expect(read.errorCode, OfficialTurnDriverReason.runtimeUnavailable);
    final lookup = await driver.lookupTurn(
      account: 'owner-1',
      turnKey: 'turn-1',
      sessionId: 'dsh-1',
      authGeneration: 1,
      sessionGeneration: 1,
    );
    expect(lookup.turns, isEmpty);
    expect(lookup.errorCode, OfficialTurnDriverReason.runtimeUnavailable);
    final ack = await driver.acknowledgeTurn(
      account: 'owner-1',
      turnKey: 'turn-1',
      sessionId: 'dsh-1',
      authGeneration: 1,
      sessionGeneration: 1,
    );
    expect(ack.accepted, isFalse);
    expect(ack.errorCode, OfficialTurnDriverReason.runtimeUnavailable);
    final submit = await driver.submitUserTurn(
      account: 'owner-1',
      sessionId: 'dsh-1',
      authGeneration: 1,
      sessionGeneration: 1,
      turn: _turn().toWritebackTurn(),
    );
    expect(submit.accepted, isFalse);
    expect(submit.errorCode, 'unsupported_capability');
  });
}
