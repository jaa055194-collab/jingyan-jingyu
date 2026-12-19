part of '../read.dart';

// ---------------------------------------------------------------------------
// Markdown → MarkdownIr
//
// Markdown is stored as source text: the reader strictly decodes UTF-8 (an
// optional UTF-8 BOM is preserved as U+FEFF so the bytes round-trip) and
// hands the text to the shared validator. No Markdown structure is
// interpreted and the source is never rewritten.
// ---------------------------------------------------------------------------

MarkdownIr _readMarkdown(Uint8List bytes, _ReadContext context) {
  context.checkTime();
  final text = _decodeUtf8Strict(bytes, 'Markdown', preserveBom: true);
  final ir = _validateRead(
    {
      'schemaVersion': 1,
      'kind': 'markdown',
      'text': text,
    },
    context,
    'Markdown',
  );
  return ir as MarkdownIr;
}
