/// R3/E1 PR2：v2 导入批次的 SQLite 发布器。
///
/// 发布在**一个数据库事务**内完成：预分配身份落库（账号/操作者/profile）、人格、
/// 会话/消息、记忆（含来源重建）、附件索引与字节、供应商草稿与绑定、对象映射，
/// 以及把批次置为 `published` 并写入回执。
/// * 事务提交成功 = 回执已持久化 → "提交成功但回执丢失" 重试直接返回原回执。
/// * 事务中任何失败整体回滚 → 重试不会重复建 AI/消息/记忆。
///
/// 模型字节（VRM）不能与数据同事务（服务层有自己的串行/配额裁决），因此在进入
/// 数据事务之前经 [ImportModelAssetSink] 端口恢复；按源 assetId 幂等（已存在同摘要
/// 资产即跳过），失败时删除本次新建的资产。
///
/// AI 配置只写清洗后的白名单：不含密钥/掩码/认证头/带凭据 URL；含密钥 provider 以
/// **禁用草稿**承接（`enabled=0`、占位密文、`key_mask='****'`），绑定冲突保留目标并报告。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import 'import.dart';
import 'import_package.dart';
import 'sqlite_import_sink.dart';

/// 目标端模型资产引用（用于幂等判定）。
class ImportModelAssetRef {
  const ImportModelAssetRef({
    required this.assetId,
    required this.sha256,
    required this.sizeBytes,
    required this.isDraft,
  });

  final String assetId;
  final String sha256;
  final int sizeBytes;
  final bool isDraft;
}

/// 模型资产恢复端口（装配层适配 W7 `VrmAssetService`；lifecycle 不直接依赖 world）。
///
/// 实现方必须经服务层（配额/串行裁决），不得直接写存储层。失败抛
/// [ImportModelFailure]。
abstract interface class ImportModelAssetSink {
  Future<ImportModelAssetRef?> find(String ownerAccountId, String assetId);

  Future<void> create(
    String ownerAccountId,
    String assetId, {
    String? displayName,
  });

  Future<void> write(String ownerAccountId, String assetId, List<int> bytes);

  Future<void> complete(
    String ownerAccountId,
    String assetId,
    String sha256,
    int sizeBytes,
  );

  Future<void> delete(String ownerAccountId, String assetId);
}

/// 模型恢复失败（安全代码）。
class ImportModelFailure implements Exception {
  const ImportModelFailure(this.code);

  final String code;

  @override
  String toString() => 'ImportModelFailure($code)';
}

/// SQLite 发布器。
final class SqliteImportPackagePublisher implements ImportPackagePublisher {
  SqliteImportPackagePublisher({
    required Database database,
    required ColumnCipher cipher,
    required SqliteImportSink sink,
    required this.clock,
    ImportModelAssetSink? models,
  }) : _database = database,
       _cipher = cipher,
       _sink = sink,
       _models = models;

  final Database _database;
  final ColumnCipher _cipher;
  final SqliteImportSink _sink;
  final ImportModelAssetSink? _models;
  final Clock clock;

  static const String _ownedAiProfilesSql = '''
SELECT p.id AS profile_id, p.account_id AS ai_account_id
FROM ai_profile p
JOIN account a ON a.id = p.account_id AND a.kind = 'ai' AND a.disabled = 0
JOIN ai_operator o ON o.ai_id = a.id
JOIN account owner ON owner.id = o.operator_id AND owner.kind = 'human' AND owner.disabled = 0
WHERE o.operator_id = ?''';

  static const Set<String> _bindingCapabilities = {
    'chat',
    'chatFast',
    'vision',
    'imageGen',
    'tts',
    'asr',
    'embedding',
  };

  /// 事务内按目标 profile 复核「自有 + 有效」（与 [_ownedAiProfilesSql] 同一口径，
  /// 只是换成按 profile 精确定位；owner 必须是有效 human）。
  static const String _ownedProfileByIdSql = '''
SELECT p.id AS profile_id, p.account_id AS ai_account_id
FROM ai_profile p
JOIN account a ON a.id = p.account_id AND a.kind = 'ai' AND a.disabled = 0
JOIN ai_operator o ON o.ai_id = a.id
JOIN account owner ON owner.id = o.operator_id AND owner.kind = 'human' AND owner.disabled = 0
WHERE o.operator_id = ? AND p.id = ?''';

  /// 冻结映射之后、发布事务内的短事务复核：目标 profile 仍属本 owner 且有效，
  /// 且不存在两个来源映射到同一目标 profile。
  Future<void> _revalidateTargetsTx(Tx tx, ImportPublishRequest request) async {
    final created = <String>{
      for (final created in request.createdProfiles)
        created['targetAiProfileId']! as String,
    };
    final targets = request.targetProfiles.values.toList();
    if (targets.toSet().length != targets.length) {
      throw const ImportPublishException(
        'duplicateTargetProfile',
        conflict: true,
      );
    }
    for (final target in targets.toSet()) {
      if (created.contains(target)) continue;
      final rows = await tx.query(_ownedProfileByIdSql, [
        request.batch.ownerAccountId,
        target,
      ]);
      if (rows.length != 1) {
        throw const ImportPublishException(
          'targetProfileUnavailable',
          conflict: true,
        );
      }
    }
  }

  /// 事务前的快速复核（避免在模型恢复等前置写入之后才发现目标已失效）。
  Future<void> _revalidateTargets(ImportPublishRequest request) async {
    final created = <String>{
      for (final created in request.createdProfiles)
        created['targetAiProfileId']! as String,
    };
    final targets = request.targetProfiles.values.toList();
    if (targets.toSet().length != targets.length) {
      throw const ImportPublishException(
        'duplicateTargetProfile',
        conflict: true,
      );
    }
    final owned = await ownedTargetProfiles(request.batch.ownerAccountId);
    for (final target in targets.toSet()) {
      if (created.contains(target)) continue;
      if (!owned.containsKey(target)) {
        throw const ImportPublishException(
          'targetProfileUnavailable',
          conflict: true,
        );
      }
    }
  }

  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  @override
  Future<Map<String, String>> ownedTargetProfiles(String ownerAccountId) async {
    final rows = await _database.query(_ownedAiProfilesSql, [ownerAccountId]);
    return <String, String>{
      for (final row in rows)
        row['profile_id']! as String: row['ai_account_id']! as String,
    };
  }

  @override
  Future<bool> identityAvailable(String ownerAccountId, String id) async {
    if (!_idPattern.hasMatch(id)) return false;
    final accounts = await _database.query(
      'SELECT 1 FROM account WHERE id = ?',
      [id],
    );
    if (accounts.isNotEmpty) return false;
    final profiles = await _database.query(
      'SELECT 1 FROM ai_profile WHERE id = ?',
      [id],
    );
    return profiles.isEmpty;
  }

  @override
  Future<Map<String, Object?>> publish(ImportPublishRequest request) async {
    final batch = request.batch;
    final owner = batch.ownerAccountId;
    final createdAssets = <String>[];

    // 0) 快速复核（冻结映射之后目标可能已被停用/转交）：先失败，避免任何前置写入。
    await _revalidateTargets(request);

    // 1) 模型字节：数据事务之外，经服务层端口恢复（幂等）。
    final modelPlan = await _restoreModels(request, createdAssets);

    try {
      return await _database.transaction((tx) async {
        final conflicts = <Map<String, Object?>>[];
        final objectMap = <List<String>>[];

        // 1.5) 事务内权威复核：目标 profile 仍自有且有效、无重复目标。
        await _revalidateTargetsTx(tx, request);

        // 2) 预分配身份：账号 + 操作者 + profile（同事务，失败整体回滚 → 无孤儿 AI）。
        for (final created in request.createdProfiles) {
          final profileId = created['targetAiProfileId']! as String;
          final accountId = created['targetAiAccountId']! as String;
          final source = created['sourceAiProfileId']! as String;
          if ((await tx.query('SELECT 1 FROM account WHERE id = ?', [
                accountId,
              ])).isNotEmpty ||
              (await tx.query('SELECT 1 FROM ai_profile WHERE id = ?', [
                profileId,
              ])).isNotEmpty) {
            throw const ImportPublishException(
              'identityConflict',
              conflict: true,
            );
          }
          final displayName = _createdDisplayName(request, source);
          await tx.execute(
            '''INSERT INTO account
               (id, display_name, kind, is_admin, disabled, password_hash,
                failed_passwords, locked_until)
               VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)''',
            [accountId, displayName],
          );
          await tx.execute(
            'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
            [accountId, owner],
          );
          await tx.execute(
            'INSERT INTO ai_profile (id, account_id) VALUES (?, ?)',
            [profileId, accountId],
          );
          objectMap.add(<String>['aiProfile', source, profileId]);
        }

        // 3) 人格：按来源 AI profile 逐卡映射到目标 profile；目标已有卡则保留并报告。
        var importedPersona = 0;
        for (final card in request.contents.personaCards) {
          final source = card['aiProfileId'];
          if (source is! String || source.isEmpty) {
            throw const ImportPublishException(
              'personaMapping',
              conflict: true,
            );
          }
          final target = request.targetProfiles[source];
          if (target == null) {
            throw const ImportPublishException(
              'personaMapping',
              conflict: true,
            );
          }
          if (await _sink.hasPersonaCardFor(tx, owner, target)) {
            conflicts.add(<String, Object?>{
              'kind': 'persona',
              'oldId': source,
              'newId': 'existing',
              'targetAiProfileId': target,
            });
            continue;
          }
          await _sink.writePersonaCard(tx, owner, target, card);
          objectMap.add(<String>['persona', source, target]);
          importedPersona++;
        }

        // 4) 会话与消息：冲突改名；落点先按原始 ID 复验删除水位再分配目标 ID。
        var importedConversations = 0;
        var importedMessages = 0;
        final conversationIdMap = <String, String>{};
        final messageIdMap = <String, String>{};
        final tombstonedSourceIds = <String>{};
        for (final conversation in request.contents.conversations) {
          var targetConversationId = conversation.oldId;
          final conflicting = await _sink.conversationExists(
            tx,
            conversation.oldId,
          );
          if (conflicting) {
            targetConversationId = request.newId('conversation');
            conversationIdMap[conversation.oldId] = targetConversationId;
            conflicts.add(<String, Object?>{
              'kind': 'conversation',
              'oldId': conversation.oldId,
              'newId': targetConversationId,
            });
          }
          final written = await _sink.writeConversation(
            tx,
            owner,
            targetConversationId,
            conversation.messages,
            messageIdFor: conflicting ? (_) => request.newId('message') : null,
          );
          messageIdMap.addAll(written.messageIdMap);
          tombstonedSourceIds.addAll(written.tombstonedSourceIds);
          for (final entry in written.messageIdMap.entries) {
            if (entry.key != entry.value) {
              conflicts.add(<String, Object?>{
                'kind': 'message',
                'oldId': entry.key,
                'newId': entry.value,
              });
            }
            objectMap.add(<String>['message', entry.key, entry.value]);
          }
          objectMap.add(<String>[
            'conversation',
            conversation.oldId,
            targetConversationId,
          ]);
          importedConversations++;
          importedMessages += written.written;
        }

        // 5) 记忆：按来源 AI profile 分组，逐组写到目标 profile；来源链接只由本批次
        //    实际写入的消息映射重建，分别统计缺失与删除水位命中。
        var importedMemories = 0;
        var memorySourceMissing = 0;
        var memoryWatermarkHits = 0;
        final bySource = <String?, List<Map<String, Object?>>>{};
        for (final memory in request.contents.memories) {
          final source = memory['aiProfileId'];
          bySource
              .putIfAbsent(
                source is String && source.isNotEmpty ? source : null,
                () => [],
              )
              .add(memory);
        }
        for (final entry in bySource.entries) {
          final String target;
          if (entry.key == null) {
            if (request.targetProfiles.length != 1) {
              throw const ImportPublishException(
                'memoryProfileMissing',
                conflict: true,
              );
            }
            target = request.targetProfiles.values.single;
          } else {
            final mapped = request.targetProfiles[entry.key];
            if (mapped == null) {
              throw const ImportPublishException(
                'memoryMapping',
                conflict: true,
              );
            }
            target = mapped;
          }
          final context = ImportMemoryLinkContext(
            messageIdMap: messageIdMap,
            tombstonedSourceIds: tombstonedSourceIds,
          );
          importedMemories += await _sink.writeMemories(
            tx,
            owner,
            entry.value,
            linkContext: context,
            targetProfileId: target,
          );
          memorySourceMissing += context.sourceMissing;
          memoryWatermarkHits += context.watermarkHits;
        }

        // 6) 附件：v2 字节从暂存文件读取；声明缺件（bytesIncluded=false）跳过。
        final stagedFiles = <String, String>{
          for (final path in batch.files.keys)
            path: request.reader.pathOf(path),
        };
        final attachments = <Map<String, Object?>>[];
        for (final attachment in request.contents.attachments) {
          if (attachment['bytesIncluded'] == false) continue;
          final conversationRaw = attachment['conversationId'];
          if (conversationRaw is String &&
              conversationIdMap.containsKey(conversationRaw)) {
            attachments.add(<String, Object?>{
              ...attachment,
              'conversationId': conversationIdMap[conversationRaw],
            });
          } else {
            attachments.add(attachment);
          }
        }
        final importedAttachments = await _sink.writeAttachments(
          tx,
          owner,
          attachments,
          stagedFiles: stagedFiles,
        );

        // 7) 非密钥 AI 配置：禁用草稿 + 绑定（冲突保留目标并报告）。
        final aiResult = await _restoreAiConfig(
          tx,
          request,
          conflicts,
          objectMap,
        );

        // 8) 对象映射。
        for (final row in objectMap) {
          await tx.execute(
            '''INSERT INTO import_object_map (batch_id, kind, source_id, target_id)
               VALUES (?, ?, ?, ?)
               ON CONFLICT(batch_id, kind, source_id) DO UPDATE SET target_id = excluded.target_id''',
            [batch.id, row[0], row[1], row[2]],
          );
        }
        for (final asset in modelPlan) {
          await tx.execute(
            '''INSERT INTO import_object_map (batch_id, kind, source_id, target_id, detail_json)
               VALUES (?, 'model', ?, ?, ?)
               ON CONFLICT(batch_id, kind, source_id) DO UPDATE SET target_id = excluded.target_id''',
            [
              batch.id,
              asset['sourceAssetId'],
              asset['targetAssetId'],
              jsonEncode(<String, Object?>{'state': asset['state']}),
            ],
          );
        }

        final imported = <String, Object?>{
          'persona': importedPersona,
          'conversations': importedConversations,
          'messages': importedMessages,
          'memories': importedMemories,
          'attachments': importedAttachments,
          'providers': aiResult.providers,
          'bindings': aiResult.bindings,
          'models': modelPlan.where((a) => a['state'] == 'restored').length,
        };
        final domains = <Map<String, Object?>>[
          <String, Object?>{
            'id': 'chatHistory',
            'state': importedConversations > 0 ? 'imported' : 'skipped',
            'counts': <String, Object?>{
              'conversations': importedConversations,
              'messages': importedMessages,
            },
          },
          <String, Object?>{
            'id': 'persona',
            'state': importedPersona > 0 ? 'imported' : 'skipped',
            'counts': <String, Object?>{'count': importedPersona},
          },
          <String, Object?>{
            'id': 'memories',
            'state': importedMemories > 0 ? 'imported' : 'skipped',
            'counts': <String, Object?>{
              'count': importedMemories,
              'sourceMissing': memorySourceMissing,
              'watermarkHits': memoryWatermarkHits,
            },
          },
          <String, Object?>{
            'id': 'attachments',
            'state': importedAttachments > 0 ? 'imported' : 'skipped',
            'counts': <String, Object?>{'count': importedAttachments},
          },
          <String, Object?>{
            'id': 'aiProviders',
            'state': aiResult.providers > 0 || aiResult.bindings > 0
                ? 'imported'
                : 'skipped',
            'counts': <String, Object?>{
              'providers': aiResult.providers,
              'bindings': aiResult.bindings,
            },
          },
          <String, Object?>{
            'id': 'uploadedModelAssets',
            'state': modelPlan.isEmpty ? 'skipped' : 'imported',
            'counts': <String, Object?>{
              'restored': modelPlan
                  .where((a) => a['state'] == 'restored')
                  .length,
              'skipped': modelPlan.where((a) => a['state'] == 'skipped').length,
            },
          },
        ];
        final receipt = <String, Object?>{
          'batchId': batch.id,
          'packageDigest': batch.packageDigest,
          'mappingVersion': batch.mappingVersion,
          'publishedAt': clock.now().toUtc().toIso8601String(),
          'imported': imported,
          'conflicts': conflicts,
          'memorySourceMissing': memorySourceMissing,
          'memoryWatermarkHits': memoryWatermarkHits,
          'createdProfiles': request.createdProfiles,
          'domains': domains,
          'declaredMissing': batch.declaredMissing,
          'models': modelPlan,
        };
        final envelope = <String, Object?>{
          'receipt': receipt,
          'imported': imported,
          'conflicts': conflicts,
          'memorySourceMissing': memorySourceMissing,
          'memoryWatermarkHits': memoryWatermarkHits,
          'domains': domains,
        };
        // 9) 回执与数据同事务落库。
        final updated = await tx.execute(
          '''UPDATE import_batches
             SET state = 'published', failure_reason = NULL, receipt_json = ?, updated_at = ?
             WHERE id = ? AND owner_account_id = ? AND state != 'published' ''',
          [
            jsonEncode(envelope),
            clock.now().toUtc().toIso8601String(),
            batch.id,
            owner,
          ],
        );
        if (updated != 1) {
          throw const ImportPublishException('batchState', conflict: true);
        }
        return envelope;
      });
    } on ImportPublishException {
      await _rollbackSideEffects(owner, createdAssets);
      rethrow;
    } on ImportRejected catch (error) {
      await _rollbackSideEffects(owner, createdAssets);
      throw ImportPublishException(error.reason, conflict: true);
    } on ImportUnsupported catch (error) {
      await _rollbackSideEffects(owner, createdAssets);
      throw ImportPublishException(error.reason, conflict: true);
    } catch (_) {
      await _rollbackSideEffects(owner, createdAssets);
      throw const ImportPublishException('publishFailed');
    }
  }

  String _createdDisplayName(ImportPublishRequest request, String source) {
    for (final profile in request.contents.sourceAiProfiles()) {
      if (profile['sourceAiProfileId'] == source) {
        final name = profile['displayName'];
        if (name is String && name.trim().isNotEmpty && name.length <= 100) {
          return name.trim();
        }
      }
    }
    return '导入的 AI';
  }

  Future<void> _rollbackSideEffects(String owner, List<String> assets) async {
    try {
      await _sink.discardWrittenBlobs();
    } catch (_) {}
    final models = _models;
    if (models == null) return;
    for (final assetId in assets) {
      try {
        await models.delete(owner, assetId);
      } catch (_) {}
    }
  }

  // --- 模型 ------------------------------------------------------------------

  Future<List<Map<String, Object?>>> _restoreModels(
    ImportPublishRequest request,
    List<String> createdAssets,
  ) async {
    final models = _models;
    if (models == null) return const <Map<String, Object?>>[];
    final owner = request.batch.ownerAccountId;
    final plan = <Map<String, Object?>>[];
    for (final asset in request.contents.modelAssets) {
      if (asset['state'] != 'included') continue;
      final sourceId = asset['assetId'];
      final path = asset['file'];
      final declaredSha = asset['sha256'];
      final declaredSize = asset['sizeBytes'];
      if (sourceId is! String ||
          sourceId.isEmpty ||
          path is! String ||
          declaredSha is! String ||
          declaredSize is! int) {
        throw const ImportPublishException('modelIndex', conflict: true);
      }
      final bytes = await request.reader.readBytes(path);
      if (bytes.length != declaredSize ||
          sha256.convert(bytes).toString() != declaredSha) {
        throw const ImportPublishException('modelBytes', conflict: true);
      }
      var targetId = sourceId;
      final existing = await models.find(owner, targetId);
      if (existing != null) {
        if (!existing.isDraft &&
            existing.sha256 == declaredSha &&
            existing.sizeBytes == declaredSize) {
          plan.add(<String, Object?>{
            'sourceAssetId': sourceId,
            'targetAssetId': targetId,
            'state': 'skipped',
          });
          continue;
        }
        if (!existing.isDraft) {
          targetId = request.newId('model');
        }
      }
      final current = targetId == sourceId ? existing : null;
      try {
        if (current == null) {
          await models.create(
            owner,
            targetId,
            displayName: asset['displayName'] as String?,
          );
          createdAssets.add(targetId);
        }
        await models.write(owner, targetId, bytes);
        await models.complete(owner, targetId, declaredSha, declaredSize);
      } on ImportModelFailure catch (error) {
        throw ImportPublishException(error.code, conflict: true);
      }
      plan.add(<String, Object?>{
        'sourceAssetId': sourceId,
        'targetAssetId': targetId,
        'state': 'restored',
      });
    }
    return plan;
  }

  // --- AI 配置 ---------------------------------------------------------------

  Future<({int providers, int bindings})> _restoreAiConfig(
    Tx tx,
    ImportPublishRequest request,
    List<Map<String, Object?>> conflicts,
    List<List<String>> objectMap,
  ) async {
    final owner = request.batch.ownerAccountId;
    var importedProviders = 0;
    var importedBindings = 0;
    final providerMap = <String, String>{};

    for (final provider in request.contents.providers) {
      final id = provider['id'];
      final name = provider['name'];
      if (id is! String ||
          !_idPattern.hasMatch(id) ||
          name is! String ||
          name.trim().isEmpty ||
          name.length > 100) {
        throw const ImportPublishException('providerIndex', conflict: true);
      }
      final capabilities = <String>[
        for (final capability
            in (provider['capabilities'] as List? ?? const []))
          if (capability is String && _bindingCapabilities.contains(capability))
            capability,
      ];
      var baseUrl = (provider['baseUrl'] as String?) ?? '';
      if (_isLoopback(baseUrl)) {
        // 设备本地端点不可迁移：按缺件承接为禁用草稿。
        baseUrl = '';
        conflicts.add(<String, Object?>{
          'kind': 'providerEndpoint',
          'oldId': id,
          'newId': 'omitted',
        });
      }
      final existing = await tx.query(
        'SELECT name, base_url, capabilities FROM providers WHERE owner_id = ? AND id = ?',
        [owner, id],
      );
      var targetId = id;
      if (existing.isNotEmpty) {
        final row = existing.single;
        if (row['name'] == name &&
            row['base_url'] == baseUrl &&
            row['capabilities'] == jsonEncode(capabilities)) {
          // 同 id 同内容：复用既有 provider（不覆盖、不重复建）。
          providerMap[id] = id;
          continue;
        }
        targetId = request.newId('provider');
        conflicts.add(<String, Object?>{
          'kind': 'provider',
          'oldId': id,
          'newId': targetId,
        });
      }
      await tx.execute(
        '''INSERT INTO providers
           (owner_id, id, name, base_url, encrypted_key, key_mask, enabled, capabilities, kind)
           VALUES (?, ?, ?, ?, ?, '****', 0, ?, 'cloud')''',
        [
          owner,
          targetId,
          name.trim(),
          baseUrl,
          // 待配置占位：不含任何真实密钥；草稿默认禁用。
          _cipher.encrypt(
            'pending-credential',
            aad: '$owner:$targetId:api_key',
          ),
          jsonEncode(capabilities),
        ],
      );
      final catalog = provider['catalog'];
      if (catalog is Map) {
        final models = catalog['models'];
        final features = catalog['features'];
        await tx.execute(
          '''INSERT INTO model_provider_catalog (owner_id, provider_id, models, features)
             VALUES (?, ?, ?, ?)
             ON CONFLICT(owner_id, provider_id) DO NOTHING''',
          [
            owner,
            targetId,
            jsonEncode(models is List ? models : const <Object?>[]),
            jsonEncode(features is List ? features : const <Object?>[]),
          ],
        );
      }
      providerMap[id] = targetId;
      objectMap.add(<String>['provider', id, targetId]);
      importedProviders++;
    }

    for (final binding in request.contents.bindings) {
      final sourceProfile = binding['aiProfileId'];
      final capability = binding['capability'];
      final providerId = binding['providerId'];
      final model = binding['model'];
      if (sourceProfile is! String ||
          capability is! String ||
          model is! String ||
          model.trim().isEmpty ||
          providerId is! String) {
        throw const ImportPublishException('bindingIndex', conflict: true);
      }
      final targetProfile = request.targetProfiles[sourceProfile];
      if (targetProfile == null) {
        throw const ImportPublishException('bindingMapping', conflict: true);
      }
      if (!_bindingCapabilities.contains(capability)) {
        conflicts.add(<String, Object?>{
          'kind': 'bindingCapability',
          'oldId': '$sourceProfile/$capability',
          'newId': 'skipped',
        });
        continue;
      }
      final targetProvider =
          providerMap[providerId] ??
          ((await tx.query(
                'SELECT 1 FROM providers WHERE owner_id = ? AND id = ?',
                [owner, providerId],
              )).isNotEmpty
              ? providerId
              : null);
      if (targetProvider == null) {
        conflicts.add(<String, Object?>{
          'kind': 'bindingProvider',
          'oldId': '$sourceProfile/$capability',
          'newId': 'skipped',
        });
        continue;
      }
      final existing = await tx.query(
        'SELECT provider_id, model FROM model_bindings '
        'WHERE owner_id = ? AND ai_profile_id = ? AND capability = ?',
        [owner, targetProfile, capability],
      );
      if (existing.isNotEmpty) {
        // 绑定冲突：保留目标并报告。
        conflicts.add(<String, Object?>{
          'kind': 'binding',
          'oldId': '$sourceProfile/$capability',
          'newId': 'existing',
        });
        continue;
      }
      await tx.execute(
        '''INSERT INTO model_bindings
           (owner_id, ai_profile_id, capability, provider_id, model)
           VALUES (?, ?, ?, ?, ?)''',
        [owner, targetProfile, capability, targetProvider, model],
      );
      final params = binding['params'];
      if (params is Map && params.isNotEmpty) {
        num? number(String key) {
          final value = params[key];
          return value is num ? value : null;
        }

        int? flag(String key) {
          final value = params[key];
          if (value is bool) return value ? 1 : 0;
          return value is num ? value.toInt() : null;
        }

        await tx.execute(
          '''INSERT INTO model_binding_params
             (owner_id, ai_profile_id, capability, temperature, top_p, thinking,
              json_mode, max_tokens, timeout_ms)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)''',
          [
            owner,
            targetProfile,
            capability,
            number('temperature'),
            number('topP'),
            flag('thinking'),
            flag('jsonMode'),
            number('maxTokens')?.toInt(),
            number('timeoutMs')?.toInt(),
          ],
        );
      }
      objectMap.add(<String>[
        'binding',
        '$sourceProfile/$capability',
        '$targetProfile/$capability',
      ]);
      importedBindings++;
    }
    return (providers: importedProviders, bindings: importedBindings);
  }

  static bool _isLoopback(String raw) {
    if (raw.isEmpty) return false;
    final uri = Uri.tryParse(raw);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    return host == '127.0.0.1' || host == 'localhost' || host == '::1';
  }
}
