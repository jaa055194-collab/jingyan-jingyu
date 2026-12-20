/// Bounded, body-free approval preview for `create_document`.
///
/// Mirrors G4a's 280-rune preview ceiling and G4b's preview shape: the owner
/// sees the target, a content overview, estimated bytes and the source before
/// approving. It never contains the full document body.
library;

import 'package:jingyu_documents/jingyu_documents.dart';

import 'models.dart';

/// Maximum preview length in Unicode scalar values (G4a ceiling).
const int kDocumentPreviewMaxRunes = 280;

/// Approval preview model for one document request.
final class DocumentPreview {
  const DocumentPreview({
    required this.name,
    required this.format,
    required this.target,
    required this.summary,
    required this.estimatedBytes,
    required this.source,
    required this.text,
    this.baseArtifactId,
    this.baseVersion,
  });

  final String name;
  final String format;

  /// `library` or `conversation:<conversationId>`.
  final String target;

  /// Bounded content overview derived from the IR.
  final String summary;
  final int estimatedBytes;
  final String source;

  /// Final bounded preview text (at most [kDocumentPreviewMaxRunes] runes).
  final String text;
  final String? baseArtifactId;
  final int? baseVersion;

  Map<String, Object?> toJson() => {
    'name': name,
    'format': format,
    'target': target,
    'summary': summary,
    'estimatedBytes': estimatedBytes,
    'source': source,
    'baseArtifactId': baseArtifactId,
    'baseVersion': baseVersion,
    'text': text,
  };
}

/// Builds the bounded approval preview for [request] / [ir].
///
/// [source] identifies the requesting execution (for example
/// `agent:<aiProfileId>/<runId>/<callId>`); callers should pass an identifier,
/// not private content. [maxRunes] defaults to the G4a 280-rune preview limit.
DocumentPreview buildDocumentPreview({
  required DocumentCreateRequest request,
  required DocumentIr ir,
  String? source,
  int maxRunes = kDocumentPreviewMaxRunes,
}) {
  if (maxRunes < 1) {
    throw ArgumentError.value(maxRunes, 'maxRunes', 'must be >= 1');
  }
  final usage = measureDocumentUsage(ir);
  final estimatedBytes = estimateDocument(ir).estimatedBytes;
  final target = request.target == null
      ? 'library'
      : 'conversation:${request.target!.conversationId}';
  final summary = _irSummary(ir, usage);
  final sourceLabel = source ?? 'agent:${request.aiProfileId}';
  final versionLabel = request.baseArtifactId == null
      ? '新产物'
      : '续改 ${request.baseArtifactId} v${request.baseVersion}';
  final raw =
      '文档预览：${request.name}（${request.format}）｜$versionLabel｜'
      '来源：$sourceLabel｜目标：$target'
      '${request.target == null ? '' : '（发送需单独审批）'}｜'
      '内容：$summary｜估算 ${formatDocumentBytes(estimatedBytes)}'
      '（$estimatedBytes 字节）';
  final text = truncateRunes(raw, maxRunes);
  return DocumentPreview(
    name: request.name,
    format: request.format,
    target: target,
    summary: summary,
    estimatedBytes: estimatedBytes,
    source: sourceLabel,
    text: text,
    baseArtifactId: request.baseArtifactId,
    baseVersion: request.baseVersion,
  );
}

String _irSummary(DocumentIr ir, DocumentUsage usage) {
  switch (ir) {
    case DocxIr():
      return '标题《${truncateRunes(ir.title, 40)}》· ${ir.paragraphs.length} 段';
    case XlsxIr():
      return '${ir.sheets.length} 张表 · ${usage.totalCells} 单元格';
    case PptxIr():
      var bullets = 0;
      for (final slide in ir.slides) {
        bullets += slide.bullets.length;
      }
      return '${ir.slides.length} 页 · $bullets 要点';
    case HtmlIr():
      return '标题《${truncateRunes(ir.title, 40)}》· ${ir.blocks.length} 块';
    case MarkdownIr():
      return '${ir.text.length} 字符';
  }
}

/// Truncates [text] to at most [maxRunes] Unicode scalar values, appending
/// `…` inside the budget when truncation happens.
String truncateRunes(String text, int maxRunes) {
  final runes = text.runes.toList(growable: false);
  if (runes.length <= maxRunes) return text;
  if (maxRunes == 1) return '…';
  return '${String.fromCharCodes(runes.take(maxRunes - 1))}…';
}

/// Bytes formatted for previews: `123 B`, `4.6 KiB`, `2.1 MiB`.
String formatDocumentBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
}
