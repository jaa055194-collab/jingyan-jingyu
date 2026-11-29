/// Device-local queue of attachments that could not be uploaded because the
/// host was unreachable. Pure Dart and JSON only; the shell owns the file copy,
/// network upload and message outbox.
library;

const pendingAttachmentVersion = 1;
const maxPendingAttachmentBytes = 128 * 1024 * 1024;

final _digestPattern = RegExp(r'^[0-9a-f]{64}$');
final _filePattern = RegExp(r'^[A-Za-z0-9._-]{1,160}$');

/// One attachment waiting for the host to become reachable.
///
/// [localId] is also the client message id used once the host has stored the
/// attachment, so a restart between upload and message submission cannot create
/// a second chat message. [fileName] is relative to the shell's pending
/// attachment directory; the local absolute path is never serialized.
class PendingAttachment {
  const PendingAttachment({
    required this.localId,
    required this.conversationId,
    required this.kind,
    required this.displayName,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.fileName,
    required this.queuedAt,
    this.attempts = 0,
    this.attachmentId,
    this.failed = false,
    this.vaultKey,
  });

  final String localId;
  final String conversationId;

  /// Host attachment kind: `image` or `file`.
  final String kind;
  final String displayName;
  final String mime;
  final int size;
  final String sha256;
  final String fileName;
  final DateTime queuedAt;
  final int attempts;

  /// Set after the host completed the upload; the message is not submitted yet.
  final String? attachmentId;

  /// A local file or permanent host refusal; automatic retry stops.
  final bool failed;

  /// Android-only: the encrypted-blob key holding the attachment bytes. Null
  /// on platforms that stage a plain file in [fileName].
  final String? vaultKey;

  bool get uploaded => attachmentId != null && attachmentId!.isNotEmpty;

  PendingAttachment copyWith({
    int? attempts,
    String? attachmentId,
    bool? failed,
  }) => PendingAttachment(
    localId: localId,
    conversationId: conversationId,
    kind: kind,
    displayName: displayName,
    mime: mime,
    size: size,
    sha256: sha256,
    fileName: fileName,
    queuedAt: queuedAt,
    attempts: attempts ?? this.attempts,
    attachmentId: attachmentId ?? this.attachmentId,
    failed: failed ?? this.failed,
    vaultKey: vaultKey,
  );

  Map<String, Object?> toJson() => {
    'localId': localId,
    'conversationId': conversationId,
    'kind': kind,
    'displayName': displayName,
    'mime': mime,
    'size': size,
    'sha256': sha256,
    'fileName': fileName,
    'queuedAt': queuedAt.toUtc().toIso8601String(),
    'attempts': attempts,
    if (attachmentId != null) 'attachmentId': attachmentId,
    if (failed) 'failed': true,
    if (vaultKey != null) 'vaultKey': vaultKey,
  };

  /// Returns null for a malformed row; the caller drops only that row.
  static PendingAttachment? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final localId = raw['localId'];
    final conversationId = raw['conversationId'];
    final kind = raw['kind'];
    final displayName = raw['displayName'];
    final mime = raw['mime'];
    final size = raw['size'];
    final sha256 = raw['sha256'];
    final fileName = raw['fileName'];
    final queuedAt = raw['queuedAt'];
    final attempts = raw['attempts'];
    final attachmentId = raw['attachmentId'];
    final failed = raw['failed'];
    final vaultKey = raw['vaultKey'];
    if (localId is! String || localId.isEmpty || localId.length > 120) {
      return null;
    }
    if (conversationId is! String || conversationId.isEmpty) return null;
    if (kind != 'image' && kind != 'file') return null;
    if (displayName is! String ||
        displayName.trim().isEmpty ||
        displayName.length > 120) {
      return null;
    }
    if (mime is! String || mime.trim().isEmpty || mime.length > 255) {
      return null;
    }
    if (size is! int || size <= 0 || size > maxPendingAttachmentBytes) {
      return null;
    }
    if (sha256 is! String || !_digestPattern.hasMatch(sha256)) return null;
    if (fileName is! String || !_filePattern.hasMatch(fileName)) return null;
    if (queuedAt is! String) return null;
    final queued = DateTime.tryParse(queuedAt);
    if (queued == null) return null;
    if (attempts is! int || attempts < 0) return null;
    if (attachmentId != null &&
        (attachmentId is! String ||
            attachmentId.isEmpty ||
            attachmentId.length > 120)) {
      return null;
    }
    if (failed != null && failed is! bool) return null;
    if (vaultKey != null &&
        (vaultKey is! String || vaultKey.isEmpty || vaultKey.length > 200)) {
      return null;
    }
    return PendingAttachment(
      localId: localId,
      conversationId: conversationId,
      kind: kind,
      displayName: displayName,
      mime: mime,
      size: size,
      sha256: sha256,
      fileName: fileName,
      queuedAt: queued.toUtc(),
      attempts: attempts,
      attachmentId: attachmentId as String?,
      failed: failed == true,
      vaultKey: vaultKey as String?,
    );
  }
}

/// Reads a versioned pending-attachment section. Unknown versions and damaged
/// rows are ignored instead of failing account startup.
List<PendingAttachment> decodePendingAttachments(Object? raw) {
  if (raw is! Map ||
      raw['version'] != pendingAttachmentVersion ||
      raw['items'] is! List) {
    return const <PendingAttachment>[];
  }
  final rows = <PendingAttachment>[];
  final seen = <String>{};
  for (final item in raw['items'] as List) {
    final row = PendingAttachment.fromJson(item);
    if (row == null || !seen.add(row.localId)) continue;
    rows.add(row);
  }
  return rows;
}

Map<String, Object?> encodePendingAttachments(
  List<PendingAttachment> attachments,
) => {
  'version': pendingAttachmentVersion,
  'items': [for (final attachment in attachments) attachment.toJson()],
};
