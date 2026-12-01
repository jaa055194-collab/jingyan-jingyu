@Timeout(Duration(minutes: 2))
/// CR-11 默认装配回归：语音信箱附件归属校验发生在留言事务内，默认闭包必须
/// 使用事务 Tx 查询（事务 Zone 内外层 Database 查询会被拒绝）。本测试用真实
/// buildHost、真实账号/AI 与直接登记的附件行，不注入任何假端口，防止默认
/// 接线退化为“Attachment verification unavailable”。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:test/test.dart';

void main() {
  const password = 'voicemail-default-password-2026-strong';
  test(
    'default host voicemail accepts own attachment and rejects foreign ones',
    () async {
      final dir = await Directory.systemTemp.createTemp('voicemail-default-');
      final host = await buildHost(config: HostConfig(dataDir: dir.path));
      try {
        final accounts = host.auth;
        final ownerId = (await accounts.bootstrapAdmin(
          displayName: 'Owner',
          password: password,
        )).value.value;
        final token = (await accounts.login(
          AccountId.parse(ownerId),
          password,
          deviceName: 'owner-device',
        )).value.accessToken;
        final session = (await accounts.scope(token)).value;
        final aiId = (await session.accounts.createAi(
          operator: AccountId.parse(ownerId),
          displayName: '小鲸',
        )).value.value;
        final otherId = (await session.accounts.createHuman(
          displayName: 'Other',
          password: password,
        )).value.value;

        final database = host.registry.services.get<Database>();
        Future<void> addAttachment(String id, String owner) => database.execute(
          '''
INSERT INTO attachments(
  id,owner_account_id,kind,mime,size,sha256,rel_path,extraction_status,created_at
) VALUES(?,?,?,?,?,?,?,?,?)
''',
          <Object?>[
            id,
            owner,
            'voice',
            'audio/wav',
            128,
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'media/$id.wav',
            'unsupported',
            '2026-12-01T00:00:00.000Z',
          ],
        );
        await addAttachment('voice-owner', ownerId);
        await addAttachment('voice-other', otherId);

        final service = host.registry.services.get<VoicemailService>();
        Future<Result<Map<String, Object?>>> leave(String audioRef) =>
            service.leaveFromOwner(
              ownerAccountId: ownerId,
              aiAccountId: aiId,
              audioRef: audioRef,
              durationMs: 4200,
              utcOffsetMinutes: 480,
            );

        final created = await leave('voice-owner');
        expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
        expect(created.value['audioRef'], 'voice-owner');
        expect(created.value['playable'], isTrue);

        final foreign = await leave('voice-other');
        expect(foreign.isErr, isTrue);
        expect(foreign.failureOrNull?.code, FailureCode.invalidArgument);

        final missing = await leave('voice-missing');
        expect(missing.isErr, isTrue);
        expect(missing.failureOrNull?.code, FailureCode.invalidArgument);

        // 非语音附件（图片）不能作为留言音频。
        await database.execute(
          '''
INSERT INTO attachments(
  id,owner_account_id,kind,mime,size,sha256,rel_path,extraction_status,created_at
) VALUES('image-owner',?,'image','image/png',128,?,?,?,?)
''',
          <Object?>[
            ownerId,
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
            'media/image-owner.png',
            'unsupported',
            '2026-12-01T00:00:00.000Z',
          ],
        );
        final notVoice = await leave('image-owner');
        expect(notVoice.isErr, isTrue);
        expect(notVoice.failureOrNull?.code, FailureCode.invalidArgument);

        // owner 是发送方：读取不记 listenedAt；附件删除后 playable 如实降级。
        final id = created.value['id']! as String;
        final senderRead = await service.get(
          ownerAccountId: ownerId,
          messageId: id,
        );
        expect(senderRead.value['listenedAt'], isNull);
        await database.execute(
          "DELETE FROM attachments WHERE id='voice-owner'",
        );
        final downgraded = await service.get(
          ownerAccountId: ownerId,
          messageId: id,
        );
        expect(downgraded.value['playable'], isFalse);
        expect(downgraded.value['audioRef'], 'voice-owner');
        final aiRead = await service.readForAi(
          aiAccountId: aiId,
          messageId: id,
        );
        expect(aiRead.isOk, isTrue, reason: '${aiRead.failureOrNull}');
        expect(aiRead.value['listenedAt'], isNotNull);

        final rows = await database.query(
          'SELECT id, audio_ref FROM voicemail_messages',
        );
        expect(rows, hasLength(1));
        expect(rows.single['audio_ref'], 'voice-owner');
      } finally {
        await host.shutdown();
        await dir.delete(recursive: true);
      }
    },
  );
}
