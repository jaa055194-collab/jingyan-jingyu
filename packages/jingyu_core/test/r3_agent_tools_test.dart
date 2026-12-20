import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:test/test.dart';

Map<String, Object?> _validArguments(String name) => switch (name) {
  listConversationsTool ||
  listGroupsTool ||
  getOwnProfileTool ||
  readPersonaTool => const {},
  readMessagesTool => const {'conversationId': 'conversation-1', 'limit': 5},
  searchMessagesTool => const {'query': 'tea', 'limit': 10},
  listFavoritesTool => const {'query': 'tea'},
  listScheduledMessagesTool => const {'scheduledId': 'scheduled-1'},
  listMomentsTool => const {'afterSeq': 0, 'limit': 10, 'topic': 'tea'},
  readMemoryTool => const {'query': 'tea', 'limit': 8},
  sendMessageTool => const {'conversationId': 'conversation-1', 'text': 'hi'},
  createScheduledMessageTool => const {
    'conversationId': 'conversation-1',
    'text': 'hi',
    'deliverAt': '2026-12-20T09:00:00Z',
  },
  writeMemoryTool => const {'text': 'remember this'},
  publishMomentTool => const {'text': 'hello', 'visibility': 'friends'},
  saveFileTool => const {
    'name': 'note.txt',
    'mime': 'text/plain',
    'text': 'hello',
  },
  listFilesTool => const {'limit': 20},
  readFileTool => const {'attachmentId': 'attachment-1'},
  createDocumentTool => const {
    'format': 'markdown',
    'name': 'note.md',
    'ir': {'schemaVersion': 1, 'kind': 'markdown', 'text': '# hi'},
    'baseArtifactId': 'doc_abc',
    'baseVersion': 1,
    'target': {'conversationId': 'conversation-1'},
  },
  _ => throw StateError('unknown tool $name'),
};

void main() {
  group('shared 17+1 tool manifest', () {
    test(
      'names all 17 existing app tools plus create_document exactly once',
      () {
        expect(jingyuExistingToolNames, hasLength(17));
        expect(jingyuAllToolNames, hasLength(18));
        expect(jingyuAgentToolDefinitions.map((tool) => tool.name).toList(), [
          'list_conversations',
          'read_messages',
          'list_groups',
          'get_own_profile',
          'search_messages',
          'list_favorites',
          'list_scheduled_messages',
          'list_moments',
          'read_memory',
          'read_persona',
          'send_message',
          'create_scheduled_message',
          'write_memory',
          'publish_moment',
          'save_file',
          'list_files',
          'read_file',
          'create_document',
        ]);
        expect(
          jingyuAgentToolDefinitions.map((tool) => tool.name).toSet(),
          hasLength(18),
        );
        for (final name in jingyuAllToolNames) {
          expect(jingyuToolDefinition(name), isNotNull, reason: name);
        }
        expect(jingyuToolDefinition('unknown_tool'), isNull);
      },
    );

    test('pins capability, tier, approval and idempotency per tool', () {
      const expected = <String, (String, JingyuToolTier, bool, bool)>{
        'list_conversations': (
          'appReadConversations',
          JingyuToolTier.exec,
          false,
          false,
        ),
        'read_messages': ('appReadMessages', JingyuToolTier.exec, false, false),
        'list_groups': ('appReadGroups', JingyuToolTier.exec, false, false),
        'get_own_profile': (
          'appReadProfile',
          JingyuToolTier.exec,
          false,
          false,
        ),
        'search_messages': ('appReadSearch', JingyuToolTier.exec, false, false),
        'list_favorites': (
          'appReadFavorites',
          JingyuToolTier.exec,
          false,
          false,
        ),
        'list_scheduled_messages': (
          'appReadSchedule',
          JingyuToolTier.exec,
          false,
          false,
        ),
        'list_moments': ('appReadMoments', JingyuToolTier.exec, false, false),
        'read_memory': ('memoryRead', JingyuToolTier.exec, false, false),
        'read_persona': ('appReadPersona', JingyuToolTier.exec, false, false),
        'send_message': ('appWriteMessage', JingyuToolTier.write, true, true),
        'create_scheduled_message': (
          'appWriteSchedule',
          JingyuToolTier.write,
          true,
          true,
        ),
        'write_memory': ('memoryWrite', JingyuToolTier.write, true, true),
        'publish_moment': ('appWriteMoment', JingyuToolTier.write, true, true),
        'save_file': ('appWriteOwnerFiles', JingyuToolTier.write, true, true),
        'list_files': ('appWriteOwnerFiles', JingyuToolTier.read, false, false),
        'read_file': ('appWriteOwnerFiles', JingyuToolTier.read, false, false),
        'create_document': (
          'appWriteDocuments',
          JingyuToolTier.write,
          true,
          true,
        ),
      };
      for (final tool in jingyuAgentToolDefinitions) {
        final row = expected[tool.name]!;
        expect(tool.capability, row.$1, reason: tool.name);
        expect(tool.tier, row.$2, reason: tool.name);
        expect(tool.requiresApproval, row.$3, reason: tool.name);
        expect(tool.idempotent, row.$4, reason: tool.name);
        expect(tool.description.trim(), isNotEmpty, reason: tool.name);
        expect(tool.inputSchema['type'], 'object', reason: tool.name);
        expect(
          tool.inputSchema['properties'],
          isA<Map<Object?, Object?>>(),
          reason: tool.name,
        );
      }
    });

    test(
      'manifest round-trips strictly and keeps a pinned canonical digest',
      () {
        final manifest = jingyuAgentToolManifest();
        final wire = manifest.toJson();
        final encoded = jsonEncode(wire);
        final decoded = jsonDecode(encoded) as Map<String, Object?>;
        final restored = JingyuToolManifest.fromJson(decoded);
        expect(restored.toJson(), wire);
        expect(restored.canonicalJson(), manifest.canonicalJson());
        expect(restored.digest(), manifest.digest());
        expect(manifest.digest(), matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(
          manifest.digest(),
          '27d30f4a4e4f8ae5978ccf189700a7001777a9003bdb1a45ddf786877bcb460e',
        );
      },
    );

    test(
      'create_document schema declares format/name/ir plus optional '
      'baseArtifactId, baseVersion and target',
      () {
        final definition = jingyuToolDefinition(createDocumentTool)!;
        final schema = definition.inputSchema;
        expect(schema['required'], ['format', 'name', 'ir']);
        expect(schema['additionalProperties'], isFalse);
        final properties = (schema['properties']! as Map).cast<String, Object?>();
        expect(
          properties.keys.toSet(),
          {'format', 'name', 'ir', 'baseArtifactId', 'baseVersion', 'target'},
        );
        expect(properties['format'], isA<Map<Object?, Object?>>());
        expect(
          (properties['format']! as Map)['enum'],
          ['docx', 'xlsx', 'pptx', 'html', 'markdown'],
        );
        final target = (properties['target']! as Map).cast<String, Object?>();
        expect(target['type'], 'object');
        expect(target['required'], ['conversationId']);
        expect(target['additionalProperties'], isFalse);
        final targetProps = (target['properties']! as Map).cast<String, Object?>();
        expect(targetProps.keys.toSet(), {'conversationId'});
        expect((properties['baseVersion']! as Map)['minimum'], 1);
        expect(
          (properties['baseArtifactId']! as Map)['type'],
          'string',
        );
      },
    );

    test(
      'manifest rejects duplicate names, bad version and partial entries',
      () {
        final tool = jingyuAgentToolDefinitions.first;
        expect(
          () => JingyuToolManifest(version: 2, tools: [tool]),
          throwsA(isA<FormatException>()),
        );
        expect(
          () => JingyuToolManifest(version: 1, tools: [tool, tool]),
          throwsA(isA<FormatException>()),
        );
        expect(
          () => JingyuToolManifest(version: 1, tools: const []),
          throwsA(isA<FormatException>()),
        );
        expect(
          () => JingyuToolManifest.fromJson({
            'version': 1,
            'tools': [tool.toJson(), tool.toJson()],
          }),
          throwsA(isA<FormatException>()),
        );
        expect(
          () => JingyuToolManifest.fromJson({'version': 1, 'tools': []}),
          throwsA(isA<FormatException>()),
        );
        expect(
          () => JingyuToolManifest.fromJson({'version': 1}),
          throwsA(isA<FormatException>()),
        );
        final write = jingyuToolDefinition(sendMessageTool)!.toJson()
          ..['requiresApproval'] = false;
        expect(
          () => JingyuToolDefinition.fromJson(write),
          throwsA(isA<FormatException>()),
        );
        final unknown = jingyuToolDefinition(sendMessageTool)!.toJson()
          ..['extra'] = true;
        expect(
          () => JingyuToolDefinition.fromJson(unknown),
          throwsA(isA<FormatException>()),
        );
      },
    );

    test(
      'canonical digest is key-order independent and argument-sensitive',
      () {
        final left = jingyuCanonicalJson({
          'b': 1,
          'a': {'y': 2, 'x': 3},
        });
        final right = jingyuCanonicalJson({
          'a': {'x': 3, 'y': 2},
          'b': 1,
        });
        expect(left, right);
        expect(left, '{"a":{"x":3,"y":2},"b":1}');
        final first = jingyuToolArgumentsDigest({
          'conversationId': 'conversation-1',
          'text': 'hi',
        });
        final reordered = jingyuToolArgumentsDigest({
          'text': 'hi',
          'conversationId': 'conversation-1',
        });
        final changed = jingyuToolArgumentsDigest({
          'conversationId': 'conversation-1',
          'text': 'bye',
        });
        expect(first, reordered);
        expect(first, isNot(changed));
        expect(first, matches(RegExp(r'^[0-9a-f]{64}$')));
      },
    );
  });

  group('shared argument validation', () {
    test('every known tool accepts a valid argument object', () {
      for (final definition in jingyuAgentToolDefinitions) {
        expect(
          () => validateJingyuToolArguments(
            definition,
            _validArguments(definition.name),
          ),
          returnsNormally,
          reason: definition.name,
        );
      }
    });

    test(
      'rejects missing, extra, ill-typed, out-of-range and non-enum args',
      () {
        void rejects(String name, Map<String, Object?> arguments) {
          expect(
            () => validateJingyuToolArguments(
              jingyuToolDefinition(name)!,
              arguments,
            ),
            throwsA(isA<JingyuToolArgumentException>()),
            reason: '$name $arguments',
          );
        }

        rejects(readMessagesTool, const {});
        rejects(readMessagesTool, const {'conversationId': 7});
        rejects(searchMessagesTool, const {'query': 'tea', 'limit': 21});
        rejects(searchMessagesTool, const {'query': 'tea', 'limit': 0});
        rejects(searchMessagesTool, const {'query': 'tea', 'extra': true});
        rejects(listFavoritesTool, const {'limit': 1.5});
        rejects(listMomentsTool, const {'afterSeq': -1});
        rejects(publishMomentTool, const {
          'text': 'hi',
          'visibility': 'public',
        });
        rejects(sendMessageTool, const {'conversationId': 'conversation-1'});
        rejects(saveFileTool, const {'name': 'a.txt', 'mime': 'text/plain'});
        rejects(readFileTool, const {
          'attachmentId': 'attachment-1',
          'extra': 1,
        });
        rejects(createDocumentTool, const {
          'format': 'rtf',
          'name': 'note.rtf',
          'ir': <String, Object?>{},
        });
        rejects(createDocumentTool, const {
          'format': 'markdown',
          'name': 'note.md',
          'ir': 'not-an-object',
        });
        rejects(createDocumentTool, const {
          'format': 'docx',
          'name': 'note.docx',
          'ir': <String, Object?>{},
          'baseVersion': 0,
        });
        rejects(createDocumentTool, const {
          'format': 'docx',
          'name': 'note.docx',
          'ir': <String, Object?>{},
          'baseArtifactId': 7,
        });
        rejects(createDocumentTool, const {
          'format': 'docx',
          'name': 'note.docx',
          'ir': <String, Object?>{},
          'target': {'conversationId': 'conversation-1', 'extra': true},
        });
        rejects(createDocumentTool, const {
          'format': 'docx',
          'name': 'note.docx',
          'ir': <String, Object?>{},
          'target': {'conversationId': 7},
        });
        rejects(createDocumentTool, const {
          'format': 'docx',
          'name': 'note.docx',
          'ir': <String, Object?>{},
          'target': <String, Object?>{},
        });
        rejects(createDocumentTool, const {
          'format': 'docx',
          'name': 'note.docx',
          'ir': <String, Object?>{},
          'target': 'conversation-1',
        });
      },
    );
  });
}
