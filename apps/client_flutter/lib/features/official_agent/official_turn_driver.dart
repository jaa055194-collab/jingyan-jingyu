/// R3/G4b phone-local committed-turn driver boundary.
///
/// The private DSH Host implements these operations over the real official
/// session: read the turns the user actually committed in the official UI
/// (new question / final answer / versioned artifacts), look one turn up by its
/// stable business ID and acknowledge a turn after the write-back succeeded.
/// The public repository ships:
///
///  * [OfficialTurnDriver] + strict committed-turn models (this file);
///  * [UnavailableOfficialTurnDriver] (honest `runtime_unavailable` failure,
///    never a fake success);
///  * a MethodChannel-independent seam so tests / private integrations inject
///    their own driver. G2's read-only page state and G3b's history import are
///    not evidence of a real committed turn: only this driver produces one.
///
/// Every call carries `authGeneration` and `sessionGeneration`. A driver (or
/// the native coordinator in front of it) must reject a revoked/stale
/// generation with `stale_generation` or `revoked` and must return committed
/// turns de-duplicated by their stable [OfficialCommittedTurn.turnKey], so the
/// same turn across a reconnect/generation keeps one identity.
///
/// No message text, persona text or artifact bytes travel through error codes
/// or logs. The committed turn models carry the turn content because that is
/// the write-back payload; callers must never log them.
library;

import 'package:jingyu_core/official_session.dart';

/// Stable driver failure codes. Unknown remote codes fail closed to
/// [runtimeUnavailable] at the caller.
abstract final class OfficialTurnDriverReason {
  static const String runtimeUnavailable = 'runtime_unavailable';
  static const String notFound = 'turn_not_found';
  static const String staleGeneration = 'stale_generation';
  static const String revoked = 'revoked';
  static const String unsupportedCapability = 'unsupported_capability';
  static const String invalidTurn = 'invalid_turn';
}

Never _bad(String key) => throw FormatException('invalid_field: $key');

String _text(Object? value, String key, {bool allowEmpty = false}) {
  if (value is! String) _bad(key);
  if (!allowEmpty && value.trim().isEmpty) _bad(key);
  return value;
}

int _int(Object? value, String key, {int min = 0}) {
  if (value is! int || value < min) _bad(key);
  return value;
}

bool _bool(Object? value, String key) {
  if (value is! bool) _bad(key);
  return value;
}

Map<String, Object?> _map(Object? value, String key) {
  if (value is! Map) _bad(key);
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) _bad(key);
    out[entry.key as String] = entry.value;
  }
  return out;
}

/// One turn the user really committed in the official DSH session.
///
/// [artifacts] reuse the core write-back artifact model (identity, version,
/// base version, name, mime and inline [OfficialWritebackArtifact.contentBase64]
/// or -- when the private integration reads it itself -- an owner attachment
/// id). [boundary] is the resolved DSH log boundary after this turn (the
/// exclusive end offset of the session log that includes it).
final class OfficialCommittedTurn {
  const OfficialCommittedTurn({
    required this.turnKey,
    this.question,
    this.questionSourceId,
    this.answer,
    this.answerSourceId,
    this.artifacts = const <OfficialWritebackArtifact>[],
    required this.boundary,
    this.occurredAtMs,
  });

  final String turnKey;
  final String? question;
  final String? questionSourceId;
  final String? answer;
  final String? answerSourceId;
  final List<OfficialWritebackArtifact> artifacts;
  final int boundary;
  final int? occurredAtMs;

  bool get hasQuestion => question != null;
  bool get hasAnswer => answer != null;

  /// Validates the turn and its boundary (throws [FormatException]).
  void validate() {
    if (boundary < 0) _bad('turn.boundary');
    toWritebackTurn().validate();
  }

  /// The write-back payload of this committed turn.
  OfficialWritebackTurn toWritebackTurn() => OfficialWritebackTurn(
    turnKey: turnKey,
    question: question,
    questionSourceId: questionSourceId,
    answer: answer,
    answerSourceId: answerSourceId,
    artifacts: List<OfficialWritebackArtifact>.unmodifiable(artifacts),
    occurredAtMs: occurredAtMs,
  );

  /// Wraps a parsed write-back turn with its resolved DSH boundary.
  factory OfficialCommittedTurn.fromWritebackTurn(
    OfficialWritebackTurn turn, {
    required int boundary,
  }) {
    if (boundary < 0) _bad('turn.boundary');
    turn.validate();
    return OfficialCommittedTurn(
      turnKey: turn.turnKey,
      question: turn.question,
      questionSourceId: turn.questionSourceId,
      answer: turn.answer,
      answerSourceId: turn.answerSourceId,
      artifacts: List<OfficialWritebackArtifact>.unmodifiable(turn.artifacts),
      boundary: boundary,
      occurredAtMs: turn.occurredAtMs,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'turnKey': turnKey,
    if (question != null)
      'question': <String, Object?>{
        'text': question,
        if (questionSourceId != null) 'sourceId': questionSourceId,
      },
    if (answer != null)
      'answer': <String, Object?>{
        'text': answer,
        if (answerSourceId != null) 'sourceId': answerSourceId,
      },
    if (artifacts.isNotEmpty)
      'artifacts': <Object?>[for (final artifact in artifacts) artifact.toJson()],
    'boundary': boundary,
    if (occurredAtMs != null) 'occurredAtMs': occurredAtMs,
  };

  /// Strict decode: unknown additive fields are ignored; wrong types, missing
  /// required fields and invalid artifact/version combinations fail closed.
  factory OfficialCommittedTurn.fromJson(Object? raw) {
    final json = _map(raw, 'turn');
    final boundary = _int(json['boundary'], 'turn.boundary');
    final rawQuestion = json['question'];
    final rawAnswer = json['answer'];
    if (rawQuestion != null && rawQuestion is! Map) _bad('turn.question');
    if (rawAnswer != null && rawAnswer is! Map) _bad('turn.answer');
    final question = rawQuestion == null
        ? null
        : _map(rawQuestion, 'turn.question');
    final answer = rawAnswer == null ? null : _map(rawAnswer, 'turn.answer');
    final rawArtifacts = json['artifacts'];
    if (rawArtifacts != null && rawArtifacts is! List) _bad('turn.artifacts');
    final turn = OfficialWritebackTurn(
      turnKey: _text(json['turnKey'], 'turn.turnKey'),
      question: question == null
          ? null
          : _text(question['text'], 'turn.question.text'),
      questionSourceId: question == null || question['sourceId'] == null
          ? null
          : _text(question['sourceId'], 'turn.question.sourceId'),
      answer: answer == null
          ? null
          : _text(answer['text'], 'turn.answer.text'),
      answerSourceId: answer == null || answer['sourceId'] == null
          ? null
          : _text(answer['sourceId'], 'turn.answer.sourceId'),
      artifacts: List<OfficialWritebackArtifact>.unmodifiable(
        <OfficialWritebackArtifact>[
          for (final item in (rawArtifacts as List?) ?? const <Object?>[])
            OfficialWritebackArtifact.fromJson(item),
        ],
      ),
      occurredAtMs: json['occurredAtMs'] == null
          ? null
          : _int(json['occurredAtMs'], 'turn.occurredAtMs'),
    );
    turn.validate();
    return OfficialCommittedTurn.fromWritebackTurn(turn, boundary: boundary);
  }
}

/// Result of [OfficialTurnDriver.readCommittedTurns] / `lookupTurn`.
///
/// [errorCode] is non-null only for an honest failure (for example
/// `runtime_unavailable`); an empty [turns] list with a null error means the
/// driver really has no such committed turn. [complete] is false when the
/// driver could only return a partial page.
final class OfficialTurnReadback {
  const OfficialTurnReadback({
    required this.turns,
    this.errorCode,
    this.complete = true,
  });

  final List<OfficialCommittedTurn> turns;
  final String? errorCode;
  final bool complete;

  OfficialCommittedTurn? turnFor(String turnKey) {
    for (final turn in turns) {
      if (turn.turnKey == turnKey) return turn;
    }
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'turns': <Object?>[for (final turn in turns) turn.toJson()],
    if (errorCode != null) 'errorCode': errorCode,
    'complete': complete,
  };

  factory OfficialTurnReadback.fromJson(Object? raw) {
    final json = _map(raw, 'readback');
    final rawTurns = json['turns'];
    if (rawTurns is! List) _bad('readback.turns');
    final errorCode = json['errorCode'] == null
        ? null
        : _text(json['errorCode'], 'readback.errorCode');
    final complete = json['complete'] == null
        ? true
        : _bool(json['complete'], 'readback.complete');
    return OfficialTurnReadback(
      turns: List<OfficialCommittedTurn>.unmodifiable(
        <OfficialCommittedTurn>[
          for (final item in rawTurns) OfficialCommittedTurn.fromJson(item),
        ],
      ),
      errorCode: errorCode,
      complete: complete,
    );
  }
}

/// Acknowledgement of one committed turn after its write-back succeeded.
final class OfficialTurnAckReceipt {
  const OfficialTurnAckReceipt({
    required this.accepted,
    this.turnKey,
    this.errorCode,
  });

  final bool accepted;
  final String? turnKey;
  final String? errorCode;

  Map<String, Object?> toJson() => <String, Object?>{
    'accepted': accepted,
    if (turnKey != null) 'turnKey': turnKey,
    if (errorCode != null) 'errorCode': errorCode,
  };

  factory OfficialTurnAckReceipt.fromJson(Object? raw) {
    final json = _map(raw, 'ack');
    return OfficialTurnAckReceipt(
      accepted: _bool(json['accepted'], 'ack.accepted'),
      turnKey: json['turnKey'] == null
          ? null
          : _text(json['turnKey'], 'ack.turnKey'),
      errorCode: json['errorCode'] == null
          ? null
          : _text(json['errorCode'], 'ack.errorCode'),
    );
  }
}

/// Receipt for the optional `submitUserTurn` boundary. G4b never forwards a
/// plain owner message to the official session: the default is an explicit
/// `unsupported_capability`, never a fake acceptance.
final class OfficialTurnSubmitReceipt {
  const OfficialTurnSubmitReceipt({
    required this.accepted,
    this.turnKey,
    this.errorCode,
  });

  final bool accepted;
  final String? turnKey;
  final String? errorCode;

  Map<String, Object?> toJson() => <String, Object?>{
    'accepted': accepted,
    if (turnKey != null) 'turnKey': turnKey,
    if (errorCode != null) 'errorCode': errorCode,
  };

  factory OfficialTurnSubmitReceipt.fromJson(Object? raw) {
    final json = _map(raw, 'submit');
    return OfficialTurnSubmitReceipt(
      accepted: _bool(json['accepted'], 'submit.accepted'),
      turnKey: json['turnKey'] == null
          ? null
          : _text(json['turnKey'], 'submit.turnKey'),
      errorCode: json['errorCode'] == null
          ? null
          : _text(json['errorCode'], 'submit.errorCode'),
    );
  }
}

/// Boundary implemented by the private official DSH integration.
///
/// It is an `abstract class` (not an interface) so the default
/// `submitUserTurn` stays explicitly unsupported even when a private driver
/// only implements the committed-turn reads.
abstract class OfficialTurnDriver {
  const OfficialTurnDriver();

  /// Turns really committed in the official session, oldest first. A driver
  /// deduplicates by `turnKey`; `sinceTurnKey` (when given) returns turns after
  /// that stable ID. Read-only: importing/reading never executes a tool or
  /// delivers input.
  Future<OfficialTurnReadback> readCommittedTurns({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    String? sinceTurnKey,
  });

  /// Looks one committed turn up by its stable business ID (ACK-loss
  /// reconciliation). Missing turn -> empty [OfficialTurnReadback] with a null
  /// error, never a fabricated turn.
  Future<OfficialTurnReadback> lookupTurn({
    required String account,
    required String turnKey,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  });

  /// Advances the driver's acknowledgement after the write-back committed.
  /// Safe to repeat; the same turn keeps one acknowledgement.
  Future<OfficialTurnAckReceipt> acknowledgeTurn({
    required String account,
    required String turnKey,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  });

  /// Optional: explicit "hand this new input to the Agent" submission. G4b
  /// does not wire it; the default is an honest unsupported capability.
  Future<OfficialTurnSubmitReceipt> submitUserTurn({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required OfficialWritebackTurn turn,
  }) async => const OfficialTurnSubmitReceipt(
    accepted: false,
    errorCode: OfficialTurnDriverReason.unsupportedCapability,
  );
}

/// Default driver: no private runtime is injected, so every read/ack fails
/// honestly with `runtime_unavailable`; nothing pretends to have committed a
/// turn.
final class UnavailableOfficialTurnDriver extends OfficialTurnDriver {
  const UnavailableOfficialTurnDriver();

  static const OfficialTurnReadback _unavailable = OfficialTurnReadback(
    turns: <OfficialCommittedTurn>[],
    errorCode: OfficialTurnDriverReason.runtimeUnavailable,
  );

  @override
  Future<OfficialTurnReadback> readCommittedTurns({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    String? sinceTurnKey,
  }) async => _unavailable;

  @override
  Future<OfficialTurnReadback> lookupTurn({
    required String account,
    required String turnKey,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async => _unavailable;

  @override
  Future<OfficialTurnAckReceipt> acknowledgeTurn({
    required String account,
    required String turnKey,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async => const OfficialTurnAckReceipt(
    accepted: false,
    errorCode: OfficialTurnDriverReason.runtimeUnavailable,
  );
}
