import 'package:client_flutter/attachments/content_ref_view.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:flutter_test/flutter_test.dart';

const String _refA = 'ref_HoaBfTGhkMaL1xBKjUdsiQ7QkJnoTrbc';

MyAttachmentItem _item({
  String sourceKind = 'message',
  String kind = 'image',
  String mime = 'image/png',
  int? size = 2048,
  int revision = 1,
  String? sourceAiId,
}) => MyAttachmentItem.fromJson(<String, Object?>{
  'refId': _refA,
  'sourceKind': sourceKind,
  'sourceId': 'src_0123456789abcdef',
  'slot': 'attachment',
  'scopeId': 'conv_0123456789abcdef',
  'attachmentId': 'att_0123456789abcdef',
  'kind': kind,
  'mime': mime,
  'size': size,
  'revision': revision,
  'contentVersion': 1,
  'createdAt': '2026-12-21T01:00:00.000000Z',
  'sourceAiId': ?sourceAiId,
});

void main() {
  group('contentRefIdForMessageAttachment (host-compatible vector)', () {
    // Vectors computed independently (Python hashlib + base64.urlsafe_b64encode)
    // from 'content-ref\u0000message\u0000<messageId>\u0000attachment', first 24
    // SHA-256 bytes, base64url without padding, prefixed with 'ref_'.
    test('matches the host ContentReferenceService.refIdFor vector', () {
      expect(
        contentRefIdForMessageAttachment('msg_0123456789abcdef'),
        'ref_HoaBfTGhkMaL1xBKjUdsiQ7QkJnoTrbc',
      );
      expect(
        contentRefIdForMessageAttachment('msg_A3-fixture-01'),
        'ref_HUS4v6A_mez7WbL0HI3V8TGMBsb6UfGz',
      );
    });

    test('refId format fits validateId (1..64, ref_ prefix, no padding)', () {
      final refId = contentRefIdForMessageAttachment('msg_0123456789abcdef');
      expect(refId, startsWith('ref_'));
      expect(refId.length, 36);
      expect(RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(refId), isTrue);
      expect(refId.contains('='), isFalse);
    });

    test('rejects an invalid message id instead of hashing it', () {
      expect(
        () => contentRefIdForMessageAttachment('bad message id'),
        throwsArgumentError,
      );
      expect(() => contentRefIdForMessageAttachment(''), throwsArgumentError);
    });
  });

  group('ContentRefView preview capability by source kind', () {
    ContentRefPreviewKind kindOf(String sourceKind, String kind, {String? ai}) =>
        ContentRefView.fromItem(
          _item(sourceKind: sourceKind, kind: kind, sourceAiId: ai),
        ).previewKind;

    test('images route to each source reader', () {
      expect(kindOf('message', 'image'), ContentRefPreviewKind.messageImage);
      expect(kindOf('group_album', 'image'), ContentRefPreviewKind.groupAlbumImage);
      expect(kindOf('moment', 'image'), ContentRefPreviewKind.momentImage);
      expect(
        kindOf('generated_image', 'image', ai: 'ai_0123456789abcdef'),
        ContentRefPreviewKind.generatedImage,
      );
    });

    test('generated image without sourceAiId, group_file image and agent image are honestly unsupported', () {
      expect(kindOf('generated_image', 'image'), ContentRefPreviewKind.unsupported);
      expect(kindOf('group_file', 'image'), ContentRefPreviewKind.unsupported);
      expect(kindOf('agent_artifact', 'image'), ContentRefPreviewKind.unsupported);
    });

    test('audio only previews for message sources; files always use the downloader', () {
      expect(kindOf('message', 'audio'), ContentRefPreviewKind.messageAudio);
      expect(kindOf('group_file', 'audio'), ContentRefPreviewKind.unsupported);
      expect(kindOf('message', 'file'), ContentRefPreviewKind.file);
      expect(kindOf('group_file', 'file'), ContentRefPreviewKind.file);
      expect(kindOf('agent_artifact', 'file'), ContentRefPreviewKind.file);
      expect(kindOf('message', 'video'), ContentRefPreviewKind.unsupported);
    });

    test('capability getters agree with previewKind', () {
      final messageImage = ContentRefView.fromItem(_item(kind: 'image'));
      expect(messageImage.canPreviewImage, isTrue);
      expect(messageImage.canPreviewAudio, isFalse);
      expect(messageImage.isDownloadableFile, isFalse);
      expect(messageImage.canPreview, isTrue);

      final audio = ContentRefView.fromItem(_item(kind: 'audio', mime: 'audio/wav'));
      expect(audio.canPreviewAudio, isTrue);
      expect(audio.canPreviewImage, isFalse);

      final file = ContentRefView.fromItem(
        _item(kind: 'file', mime: 'application/pdf', sourceKind: 'group_file'),
      );
      expect(file.isDownloadableFile, isTrue);
      expect(file.canPreviewImage, isFalse);

      final unsupported = ContentRefView.fromItem(
        _item(kind: 'video', mime: 'video/mp4'),
      );
      expect(unsupported.canPreview, isFalse);
      expect(unsupported.previewKind, ContentRefPreviewKind.unsupported);
    });
  });

  group('ContentRefView shared labels and formatting', () {
    test('source labels and summaries', () {
      final file = ContentRefView.fromItem(
        _item(
          sourceKind: 'group_file',
          kind: 'file',
          mime: 'application/pdf',
          size: 1536,
        ),
      );
      expect(file.sourceLabel, '群文件');
      expect(file.kindLabel, '文件');
      expect(
        file.summary,
        '群文件 · 文件 · 1.5 KB · ${ContentRefView.formatLocalTime(DateTime.utc(2026, 12, 21, 1, 0, 0))}',
      );
      expect(
        ContentRefView.fromItem(_item(sourceKind: 'generated_image', sourceAiId: 'ai_0123456789abcdef')).sourceLabel,
        '生成图',
      );
      expect(
        ContentRefView.fromItem(_item(sourceKind: 'agent_artifact')).sourceLabel,
        'Agent 产物',
      );
      expect(
        ContentRefView.fromItem(_item(sourceKind: 'message', kind: 'audio')).kindLabel,
        '语音',
      );
    });

    test('formatBytes is deterministic', () {
      expect(ContentRefView.formatBytes(0), '0 B');
      expect(ContentRefView.formatBytes(1023), '1023 B');
      expect(ContentRefView.formatBytes(1024), '1 KB');
      expect(ContentRefView.formatBytes(1536), '1.5 KB');
      expect(ContentRefView.formatBytes(1024 * 1024), '1 MB');
      expect(ContentRefView.formatBytes(12 * 1024 * 1024 + 512 * 1024), '12.5 MB');
      expect(ContentRefView.formatBytes(1024 * 1024 * 1024), '1 GB');
      expect(ContentRefView.formatBytes(-1), '大小未知');
    });

    test('formatLocalTime pads and uses local time', () {
      final time = DateTime.utc(2026, 1, 2, 3, 4, 5);
      final local = time.toLocal();
      String two(int v) => v.toString().padLeft(2, '0');
      expect(
        ContentRefView.formatLocalTime(time),
        '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}',
      );
    });

    test('titles stay safe and save names derive from MIME when no name exists', () {
      final file = ContentRefView.fromItem(
        _item(kind: 'file', mime: 'application/pdf', sourceKind: 'message'),
      );
      expect(file.title, '文件 kJnoTrbc');
      expect(file.suggestedFileName, '文件-kJnoTrbc.pdf');
      expect(file.suggestedFileName.contains('/'), isFalse);
      expect(file.suggestedFileName.contains(r'\'), isFalse);

      final unknownMime = ContentRefView.fromItem(
        _item(kind: 'file', mime: 'application/x-custom'),
      );
      expect(unknownMime.suggestedFileName, '文件-kJnoTrbc');

      final textFile = ContentRefView.fromItem(
        _item(kind: 'file', mime: 'text/plain; charset=utf-8'),
      );
      expect(textFile.suggestedFileName, '文件-kJnoTrbc.txt');
    });
  });

  group('ContentRefView.chatFile', () {
    test('derives the deterministic refId and sanitizes the name', () {
      final view = ContentRefView.chatFile(
        messageId: 'msg_0123456789abcdef',
        conversationId: 'conv_0123456789abcdef',
        name: '../../evil\\report.pdf',
      );
      expect(view.refId, _refA);
      expect(view.sourceKind, ContentRefSourceKind.message);
      expect(view.sourceId, 'msg_0123456789abcdef');
      expect(view.scopeId, 'conv_0123456789abcdef');
      expect(view.kind, 'file');
      expect(view.previewKind, ContentRefPreviewKind.file);
      expect(view.title, 'report.pdf');
      expect(view.suggestedFileName, 'report.pdf');
      expect(view.size, isNull);
      expect(view.revision, 0);
      expect(view.summary, '聊天消息 · 文件');
    });

    test('without a name, derives a safe name from the refId', () {
      final view = ContentRefView.chatFile(
        messageId: 'msg_0123456789abcdef',
        conversationId: 'conv_0123456789abcdef',
      );
      expect(view.title, '文件 kJnoTrbc');
      expect(view.suggestedFileName, '文件-kJnoTrbc');
    });

    test('rejects an invalid message id', () {
      expect(
        () => ContentRefView.chatFile(
          messageId: 'bad message',
          conversationId: 'conv_0123456789abcdef',
        ),
        throwsArgumentError,
      );
    });
  });
}
