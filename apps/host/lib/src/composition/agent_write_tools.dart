import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show AgentTool, ApprovalTier, ToolExecutionResult;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';

import '../../message_event_publisher.dart';
import '../agent/agent_app_tools.dart';
import '../agent/agent_broker.dart';
import '../agent/agent_owner_files.dart';
import '../agent/agent_policy_store.dart';
import '../ai/memory/memory_collection_gate.dart';
import '../ai/memory/memory_store.dart';
import '../ai/memory/owner_auto_memory.dart';
import '../audit/audit_log.dart';
import '../messages/message_store.dart';
import '../messages/messages_module.dart';
import '../messages/scheduled.dart';
import '../moments/moments_service.dart';
import '../storage/database.dart';

/// Existing domain services reused by composition. No new cross-module edge is
/// created inside `src/agent`; this composition root owns the wiring.
typedef AgentWriteToolPorts = ({
  Database database,
  MessageStore store,
  HistoryMembershipCheck membership,
  ScheduledMessageService scheduled,
  MomentService moments,
  MemoryStore memory,
  MessageEventPublisher? publisher,
  AgentOwnerFileService ownerFiles,
});

const _maxTextRunes = 500;
const _visibilities = {'self', 'friends', 'all'};

/// Four owner-on-behalf writes. Every one acts as the launch owner — never as
/// the AI — re-reads the run's live policy, reuses the app's own domain
/// authorization and writes exactly one bounded, body-free audit row.
///
/// The write tier keeps the harness approval gate asking on every call, and
/// the policy store refuses to persist an `always` grant for these names.
final class AgentWriteTools {
  AgentWriteTools({
    required this.ports,
    required this.launch,
    required this.clock,
    required this.audit,
    this.documents,
  });

  final AgentWriteToolPorts ports;
  final AgentRunLaunch launch;
  final Clock clock;
  final AuditLog audit;

  /// R3/D2 `create_document` executor (PR1 pipeline over the real SQLite
  /// document library). When it is not wired the tool is simply not exposed;
  /// the shared capability gate stays fail-closed either way.
  final DocumentPipeline? documents;

  List<AgentTool> tools() => [
    _send(),
    _schedule(),
    _memory(),
    _moment(),
    _saveTextFile(),
    if (documents != null) _createDocument(),
  ];

  AgentTool _createDocument() {
    final definition = jingyuToolDefinition(createDocumentTool)!;
    return AgentTool(
      name: createDocumentTool,
      tier: ApprovalTier.write,
      description: definition.description,
      parameters: definition.inputSchema,
      execute: (arguments, cancelToken, onUpdate) =>
          _guard(createDocumentTool, arguments, () async {
            final pipeline = documents;
            if (pipeline == null) throw const _Unavailable();
            // The in-process agent loop does not hand its provider tool-call id
            // to the callback, so the logical call id is derived from the run,
            // tool and canonical arguments (same rule as `_idempotencyKey`).
            // A changed argument therefore becomes a NEW call that must be
            // approved again; a byte-identical retry reuses the receipt.
            final callId = _idempotencyKey(createDocumentTool, arguments);
            final invocation = ToolInvocation(
              ownerId: launch.ownerId,
              aiProfileId: launch.ai.value,
              runId: launch.id,
              generation: 1,
              callId: callId,
              toolName: createDocumentTool,
              arguments: arguments,
            );
            final result = await pipeline.execute(
              ToolHandlerRequest(
                invocation: invocation,
                definition: definition,
                claimToken: callId,
                argumentsDigest: jingyuToolArgumentsDigest(arguments),
              ),
            );
            if (result.succeeded) {
              return result.output ?? const <String, Object?>{};
            }
            switch (result.errorCode) {
              case DocumentPipelineErrorCode.invalidArguments:
              case DocumentPipelineErrorCode.invalidName:
              case DocumentPipelineErrorCode.invalidArtifactId:
              case DocumentPipelineErrorCode.unsupportedFormat:
              case DocumentPipelineErrorCode.formatMismatch:
              case DocumentPipelineErrorCode.invalidDocumentIr:
              case DocumentPipelineErrorCode.documentBudgetExceeded:
              case DocumentPipelineErrorCode.invalidDocumentOutput:
                throw const _InvalidArguments();
              default:
                return {'error': result.errorCode ?? 'document_failed'};
            }
          }),
    );
  }

  AgentTool _send() => AgentTool(
    name: sendMessageTool,
    tier: ApprovalTier.write,
    description:
        'Send ONE text message on the owner\'s behalf into a conversation the '
        'owner can post in. It is sent as the owner, never as the AI, and '
        'needs explicit approval. Text is at most $_maxTextRunes characters. '
        'No attachments and no images.',
    parameters: const {
      'type': 'object',
      'properties': {
        'conversationId': {
          'type': 'string',
          'description':
              'A conversation id returned by list_conversations or '
              'list_groups. Any conversation the owner cannot post in is '
              'not visible.',
        },
        'text': {'type': 'string', 'description': 'The message text.'},
      },
      'required': ['conversationId', 'text'],
      'additionalProperties': false,
    },
    execute: (arguments, cancelToken, onUpdate) =>
        _guard(sendMessageTool, arguments, () async {
          final args = _arguments(sendMessageTool, arguments, const {
            'conversationId',
            'text',
          });
          final conversationId = _conversationId(args['conversationId']);
          final text = _boundedText(args['text']);
          // The app's own send authorization: the same membership/posting
          // check the HTTP send route performs before its append.
          if (!await ports.membership.canPost(launch.ownerId, conversationId)) {
            throw const _NotVisible();
          }
          final appended = await ports.store.append(
            conversationId: conversationId,
            senderId: launch.ownerId,
            clientMsgId: _idempotencyKey(sendMessageTool, arguments),
            kind: MessageKind.text,
            body: _messageBody(text),
          );
          if (appended.isErr) throw const _Unavailable();
          final message = appended.value.message;
          if (!appended.value.duplicate) {
            // Best-effort fan-out only; the durable row is already committed.
            try {
              ports.publisher?.publishMessageEvent(message.toPayload());
            } catch (_) {}
          }
          return {
            'conversationId': conversationId,
            'messageId': message.messageId,
          };
        }),
  );

  AgentTool _schedule() => AgentTool(
    name: createScheduledMessageTool,
    tier: ApprovalTier.write,
    description:
        'Schedule ONE text message to be delivered later on the owner\'s '
        'behalf into a conversation the owner can post in. It is scheduled '
        'as the owner, needs explicit approval and text is at most '
        '$_maxTextRunes characters. deliverAt must be a future UTC timestamp. '
        'No attachments.',
    parameters: const {
      'type': 'object',
      'properties': {
        'conversationId': {
          'type': 'string',
          'description':
              'A conversation id the owner can post in. Any other '
              'conversation is not visible.',
        },
        'text': {'type': 'string', 'description': 'The message text.'},
        'deliverAt': {
          'type': 'string',
          'description': 'Future UTC timestamp, for example 2026-12-13T09:00Z.',
        },
      },
      'required': ['conversationId', 'text', 'deliverAt'],
      'additionalProperties': false,
    },
    execute: (arguments, cancelToken, onUpdate) =>
        _guard(createScheduledMessageTool, arguments, () async {
          final args = _arguments(createScheduledMessageTool, arguments, const {
            'conversationId',
            'text',
            'deliverAt',
          });
          final conversationId = _conversationId(args['conversationId']);
          final text = _boundedText(args['text']);
          final deliverAt = _deliverAt(args['deliverAt']);
          // The service revalidates the future instant and the sender's
          // posting access in the transaction that inserts the row.
          final result = await ports.scheduled.schedule(
            conversationId: conversationId,
            senderId: launch.ownerId,
            kind: MessageKind.text,
            body: _messageBody(text),
            deliverAt: deliverAt,
            clientScheduledId: _idempotencyKey(
              createScheduledMessageTool,
              arguments,
            ),
          );
          if (result.isErr) {
            if (result.failureOrNull!.code == FailureCode.invalidArgument) {
              throw const _InvalidArguments();
            }
            throw const _NotVisible();
          }
          return {
            'scheduledId': result.value['id'],
            'conversationId': result.value['conversationId'],
            'deliverAt': result.value['deliverAt'],
            'status': result.value['status'],
          };
        }),
  );

  AgentTool _memory() => AgentTool(
    name: writeMemoryTool,
    tier: ApprovalTier.write,
    description:
        'Store ONE short note as this AI\'s owner-private memory. The note is '
        'recorded as a model claim, so it stays pending until the owner '
        'confirms it. It needs explicit approval and is at most '
        '$_maxTextRunes characters.',
    parameters: const {
      'type': 'object',
      'properties': {
        'text': {'type': 'string', 'description': 'The note to remember.'},
      },
      'required': ['text'],
      'additionalProperties': false,
    },
    execute: (arguments, cancelToken, onUpdate) =>
        _guard(writeMemoryTool, arguments, () async {
          final args = _arguments(writeMemoryTool, arguments, const {'text'});
          final text = _boundedText(args['text']);
          final optedOut = await _collectionOptedOut(text);
          final scopeKey = 'private:${launch.ai.value}:${launch.ownerId}';
          // Every stamp comes from the authenticated launch, never from the
          // model: the owner-private authorizer accepts only this scope, this
          // owner as source and the accepted-at source message of this run. The
          // deterministic key makes a retry a no-op, and the pool bound lives
          // in capture so a replay never reports a spurious refused capture.
          final captured = await ports.memory.capture(
            MemoryCandidate(
              owningOperatorId: launch.ownerId,
              aiProfileId: launch.ai.value,
              sourceAccountId: launch.ownerId,
              aboutAccountId: launch.ownerId,
              scopeKey: scopeKey,
              sourceMessageIds: [launch.sourceMessageId],
              body: text,
              overlappingTiers: const [MemoryTier.t0],
              evidence: EvidenceLevel.modelClaim,
              userOptedOut: optedOut,
            ),
            captureKey: _idempotencyKey(writeMemoryTool, arguments),
            maxEntries: OwnerAutoMemory.maxEntries,
          );
          if (captured.isErr) throw const _Unavailable();
          final record = captured.value;
          if (record == null) return {'captured': false};
          return {
            'captured': true,
            'memoryId': record.id,
            'status': record.status.name,
          };
        }),
  );

  AgentTool _moment() => AgentTool(
    name: publishMomentTool,
    tier: ApprovalTier.write,
    description:
        'Publish ONE text moment as the owner. It is never published under '
        'the AI\'s own identity and needs explicit approval. visibility is '
        'self, friends or all and defaults to self. Text is at most 2000 '
        'characters and carries at most one topic. No images.',
    parameters: const {
      'type': 'object',
      'properties': {
        'text': {'type': 'string', 'description': 'The moment text.'},
        'visibility': {
          'type': 'string',
          'enum': ['self', 'friends', 'all'],
          'default': 'self',
        },
        'topic': {
          'type': 'string',
          'description': 'Optional single topic, at most 30 characters.',
        },
      },
      'required': ['text'],
      'additionalProperties': false,
    },
    execute: (arguments, cancelToken, onUpdate) =>
        _guard(publishMomentTool, arguments, () async {
          final args = _arguments(publishMomentTool, arguments, const {
            'text',
            'visibility',
            'topic',
          });
          final text = _momentText(args['text']);
          final visibility = _visibility(args['visibility']);
          final topic = _topic(args['topic']);
          final published = await ports.moments.publish(
            authorAccountId: launch.ownerId,
            text: text,
            visibility: visibility,
            topics: topic == null ? const [] : [topic],
            clientMomentId: _idempotencyKey(publishMomentTool, arguments),
          );
          if (published.isErr) {
            if (published.failureOrNull!.code == FailureCode.invalidArgument) {
              throw const _InvalidArguments();
            }
            throw const _NotVisible();
          }
          return {'momentId': published.value['id'], 'visibility': visibility};
        }),
  );

  AgentTool _saveTextFile() => AgentTool(
    name: saveFileTool,
    tier: ApprovalTier.write,
    description:
        'Save ONE UTF-8 text file into the owner\'s own attachment library, '
        'never into the agent workspace. Needs explicit approval. The content '
        'is at most 256 KiB. The result is a durable attachment id, not a message.',
    parameters: const {
      'type': 'object',
      'properties': {
        'name': {
          'type': 'string',
          'description':
              'Display filename, 1..200 chars, no separators/control chars.',
        },
        'mime': {
          'type': 'string',
          'description':
              'text/plain, text/markdown, text/csv, text/html, application/json, application/xml or application/rtf. For application/rtf use a .rtf name, start with {\\rtf1, end with }, keep the envelope ASCII, and encode non-ASCII text as \\uN? escapes.',
        },
        'text': {'type': 'string', 'description': 'The UTF-8 file content.'},
      },
      'required': ['name', 'mime', 'text'],
      'additionalProperties': false,
    },
    execute: (arguments, cancelToken, onUpdate) {
      OwnerFileItem? saved;
      return _guard(
        saveFileTool,
        arguments,
        () async {
          final args = _arguments(saveFileTool, arguments, const {
            'name',
            'mime',
            'text',
          });
          final name = _ownerFileName(args['name']);
          final mime = _ownerFileMime(args['mime']);
          final content = _ownerFileText(args['text']);
          final result = await ports.ownerFiles.save(
            ownerId: launch.ownerId,
            runId: launch.id,
            idempotencyKey: _idempotencyKey(saveFileTool, args),
            name: name,
            mime: mime,
            content: content,
          );
          if (result.isErr) {
            final failure = result.failureOrNull!;
            if (failure.code == FailureCode.rateLimited) {
              return {'error': 'owner_file_budget_exceeded', 'captured': false};
            }
            if (failure.code == FailureCode.invalidArgument) {
              throw const _InvalidArguments();
            }
            throw const _Unavailable();
          }
          saved = result.value;
          return {
            ...saved!.toJson(includeDuplicate: true),
            'captured': !saved!.duplicate,
          };
        },
        rollback: () async {
          final item = saved;
          if (item == null || item.duplicate) return;
          // Compensation: the audit failure that triggers a rollback is often a
          // DB failure, so one immediate retry is worth attempting before the
          // call is reported as failed with a possibly-surviving file.
          var result = await ports.ownerFiles.delete(
            ownerId: launch.ownerId,
            attachmentId: item.attachmentId,
          );
          if (result.isErr) {
            result = await ports.ownerFiles.delete(
              ownerId: launch.ownerId,
              attachmentId: item.attachmentId,
            );
          }
          if (result.isErr) {
            throw StateError('owner file rollback failed');
          }
        },
      );
    },
  );

  Future<ToolExecutionResult> _guard(
    String tool,
    Map<String, dynamic> arguments,
    Future<Map<String, Object?>> Function() body, {
    Future<void> Function()? rollback,
  }) async {
    final capability = agentAppToolCapability(tool)!;
    var outcome = 'error';
    var itemCount = 0;
    var rolledBack = false;
    var rollbackFailed = false;
    Future<void> rollbackOnce() async {
      if (rollback == null || rolledBack) return;
      rolledBack = true;
      try {
        await rollback();
      } catch (_) {
        // A failed rollback is recorded as a bounded scalar on the audit row;
        // it must never mask the original failure or turn it into success.
        rollbackFailed = true;
      }
    }

    try {
      // The same revocation discipline as the supervisor's beforeToolCall
      // hook: re-read the live policy immediately before touching owner data.
      final fresh = await launch.hooks.readPolicy();
      if (fresh == null ||
          !fresh.enabled ||
          fresh.scenarios[AgentScenario.privateChat] != true ||
          !fresh.capabilityEnabled(capability) ||
          fresh.grantFor(tool) == AgentToolGrant.deny) {
        outcome = 'policy_revoked';
        throw StateError('Agent tool policy revoked this call');
      }
      final payload = await body();
      itemCount = payload['captured'] == false ? 0 : 1;
      outcome = payload['error'] == 'owner_file_budget_exceeded'
          ? 'budget_exceeded'
          : 'ok';
      return ToolExecutionResult.text(jsonEncode(payload));
    } on _InvalidArguments {
      outcome = 'invalid_argument';
      await rollbackOnce();
      throw ArgumentError('Invalid $tool arguments');
    } on _NotVisible {
      outcome = 'not_visible';
      await rollbackOnce();
      throw StateError('$tool is unavailable');
    } catch (_) {
      await rollbackOnce();
      throw StateError('$tool is unavailable');
    } finally {
      // An audit failure is also fail-closed: no success reaches the model.
      try {
        await audit.record(
          AuditEntry(
            at: clock.now(),
            actorId: launch.ownerId,
            action: 'agent.app_tool.call',
            targetKind: 'agent_run',
            targetId: launch.id,
            meta: {
              'tool': tool,
              'capability': capability.name,
              'outcome': outcome,
              'itemCount': itemCount,
              'truncated': false,
              'rollbackFailed': rollbackFailed,
              'argsSummary': agentAppToolArgumentsSummary(tool, arguments),
            },
          ),
        );
      } catch (_) {
        await rollbackOnce();
        throw StateError('$tool is unavailable');
      }
    }
  }

  /// The standing collection ban applies to the trusted source text of this
  /// run as well as the model's note: an owner who said "do not remember" is
  /// never collected from, even through an approved write.
  Future<bool> _collectionOptedOut(String text) async {
    if (memoryCollectionOptedOut(text)) return true;
    final source = await ports.store.read(
      conversationId: launch.conversationId,
      messageId: launch.sourceMessageId,
    );
    final sourceText = source.isOk ? source.value.body['text'] : null;
    return sourceText is String && memoryCollectionOptedOut(sourceText);
  }

  /// Deterministic idempotency key for one logical write: the run id, the tool
  /// and a canonical encoding of the model arguments. A retry of the same call
  /// (for example after an audit failure) reuses the key, so the message store
  /// and the moment service return the existing row instead of writing a second
  /// one. The key is an opaque digest, never the body.
  String _idempotencyKey(String tool, Map<String, dynamic> arguments) {
    final keys = arguments.keys.toList()..sort();
    final canonical = jsonEncode({
      'run': launch.id,
      'tool': tool,
      'args': {for (final key in keys) key: arguments[key]},
    });
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  /// A malformed or past instant is refused before the domain call; the
  /// service revalidates the same instant with its own clock in its insert.
  /// An explicit UTC designator is required so the instant is never guessed
  /// from the host's local zone.
  DateTime _deliverAt(Object? raw) {
    if (raw is! String || raw.length > 64) throw const _InvalidArguments();
    if (!raw.endsWith('Z') && !RegExp(r'[+-]\d{2}:\d{2}$').hasMatch(raw)) {
      throw const _InvalidArguments();
    }
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) throw const _InvalidArguments();
    final at = parsed.toUtc();
    if (!at.isAfter(clock.now().toUtc())) throw const _InvalidArguments();
    return at;
  }

  Map<String, Object?> _messageBody(String text) => {
    'text': text,
    'source': 'agent',
    'activityRefs': <String>[],
  };
}

final class _InvalidArguments implements Exception {
  const _InvalidArguments();
}

final class _NotVisible implements Exception {
  const _NotVisible();
}

final class _Unavailable implements Exception {
  const _Unavailable();
}

Map<String, dynamic> _arguments(
  String tool,
  Map<String, dynamic> arguments,
  Set<String> allowed,
) {
  for (final key in arguments.keys) {
    if (!allowed.contains(key)) throw const _InvalidArguments();
  }
  return arguments;
}

String _ownerFileName(Object? raw) {
  if (raw is! String ||
      raw.trim() != raw ||
      raw.isEmpty ||
      raw.runes.length > 200 ||
      raw.contains('/') ||
      raw.contains('\\') ||
      raw.runes.any((rune) => rune < 0x20 || rune == 0x7f)) {
    throw const _InvalidArguments();
  }
  return raw;
}

String _ownerFileMime(Object? raw) {
  if (raw is! String || !AgentOwnerFileService.allowedMimes.contains(raw)) {
    throw const _InvalidArguments();
  }
  return raw;
}

List<int> _ownerFileText(Object? raw) {
  if (raw is! String) throw const _InvalidArguments();
  final bytes = utf8.encode(raw);
  if (bytes.length > 256 * 1024) throw const _InvalidArguments();
  return bytes;
}

String _conversationId(Object? raw) {
  if (raw is! String) throw const _InvalidArguments();
  try {
    return validateId(raw, kind: 'conversation');
  } on FormatException {
    throw const _InvalidArguments();
  }
}

String _boundedText(Object? raw) {
  if (raw is! String ||
      raw.trim().isEmpty ||
      raw.runes.length > _maxTextRunes) {
    throw const _InvalidArguments();
  }
  return raw;
}

String _momentText(Object? raw) {
  if (raw is! String ||
      raw.trim().isEmpty ||
      raw.length > MomentService.maxTextLength) {
    throw const _InvalidArguments();
  }
  return raw;
}

String _visibility(Object? raw) {
  if (raw == null) return 'self';
  if (raw is! String || !_visibilities.contains(raw)) {
    throw const _InvalidArguments();
  }
  return raw;
}

String? _topic(Object? raw) {
  if (raw == null) return null;
  if (raw is! String) throw const _InvalidArguments();
  final topic = raw.trim();
  if (topic.isEmpty || topic.length > MomentService.maxTopicLength) {
    throw const _InvalidArguments();
  }
  return topic;
}
