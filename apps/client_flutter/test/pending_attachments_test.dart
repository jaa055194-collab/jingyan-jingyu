import 'package:client_flutter/attachments/pending_attachments.dart';
import 'package:flutter_test/flutter_test.dart';

PendingAttachment _row({
  String localId = 'a-1',
  String conversationId = 'c',
  String kind = 'image',
  String displayName = 'photo.png',
  int size = 4,
  String fileName = 'a-1.bin',
  int attempts = 0,
  String? attachmentId,
  bool failed = false,
  String? vaultKey,
}) => PendingAttachment(
  localId: localId,
  conversationId: conversationId,
  kind: kind,
  displayName: displayName,
  mime: 'image/png',
  size: size,
  sha256: List<String>.filled(64, 'a').join(),
  fileName: fileName,
  queuedAt: DateTime.utc(2026, 11, 29),
  attempts: attempts,
  attachmentId: attachmentId,
  failed: failed,
  vaultKey: vaultKey,
);

void main() {
  test('pending attachment rows round-trip through the versioned section', () {
    final encoded = encodePendingAttachments([
      _row(),
      _row(
        localId: 'a-2',
        kind: 'file',
        displayName: 'report.pdf',
        fileName: 'a-2.bin',
        attempts: 2,
        attachmentId: 'attachment-1',
        failed: true,
        vaultKey: 'pending-attachment|a-2',
      ),
    ]);
    final decoded = decodePendingAttachments(encoded);
    expect(decoded.map((row) => row.localId), ['a-1', 'a-2']);
    expect(decoded.last.attachmentId, 'attachment-1');
    expect(decoded.last.failed, isTrue);
    expect(decoded.last.attempts, 2);
    expect(decoded.last.vaultKey, 'pending-attachment|a-2');
  });

  test('unknown versions and damaged rows are ignored', () {
    expect(decodePendingAttachments({'version': 2, 'items': []}), isEmpty);
    final decoded = decodePendingAttachments({
      'version': 1,
      'items': [
        _row().toJson(),
        {..._row(localId: 'a-2').toJson(), 'sha256': 'bad'},
        {..._row(localId: 'a-3').toJson(), 'kind': 'voice'},
        {..._row(localId: 'a-4').toJson(), 'vaultKey': ''},
        _row().toJson(), // duplicate local id
        {'localId': 'a-5'},
      ],
    });
    expect(decoded.map((row) => row.localId), ['a-1']);
  });
}
