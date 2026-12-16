/// Streaming HTML writer for the restricted block IR.
///
/// The output is one complete, self-contained static HTML document: no
/// scripts, no event-handler attributes, no external styles/fonts/images and
/// no links. Every IR string is escaped as text; the only markup comes from
/// the typed block structure (heading levels 1..6, paragraphs, ordered and
/// unordered lists). A strict Content-Security-Policy meta element reinforces
/// that the document cannot load or execute anything.
///
/// Internal newlines are kept literally in the text and rendered by
/// `white-space: pre-wrap`, so a paragraph's line structure survives without
/// turning text into raw HTML (e.g. `<br>`).
library;

import 'dart:convert';
import 'dart:typed_data';

import '../errors.dart';
import '../ir.dart';
import 'byte_utils.dart';

const String _csp =
    "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'";

const String _css = '''
:root { color-scheme: light; }
* { box-sizing: border-box; }
html { -webkit-text-size-adjust: 100%; }
body {
  margin: 0;
  padding: 32px 20px 64px;
  background: #f3f5f8;
  color: #1f2933;
  font-family: "Segoe UI", "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif;
  font-size: 16px;
  line-height: 1.8;
  overflow-wrap: anywhere;
}
.document {
  max-width: 820px;
  margin: 0 auto;
  padding: 40px 44px 48px;
  background: #ffffff;
  border: 1px solid #e2e7ed;
  border-radius: 12px;
}
.document-title {
  margin: 0 0 28px;
  padding: 0 0 16px;
  border-bottom: 1px solid #e8ecf1;
  color: #141c26;
  font-size: 28px;
  font-weight: 700;
  line-height: 1.35;
}
h1, h2, h3, h4, h5, h6 {
  margin: 28px 0 12px;
  color: #18212f;
  font-weight: 650;
  line-height: 1.4;
}
h1 { font-size: 25px; }
h2 { font-size: 22px; }
h3 { font-size: 20px; }
h4 { font-size: 18px; }
h5 { font-size: 16px; }
h6 { font-size: 15px; color: #44505f; }
p { margin: 0 0 14px; }
ul, ol { margin: 0 0 14px; padding-left: 1.7em; }
li { margin: 0 0 6px; }
li > p { margin: 0; }
.document-title, h1, h2, h3, h4, h5, h6, p, li { white-space: pre-wrap; }
</style>
''';

/// Builds the complete static HTML document for [ir] as lazily encoded UTF-8
/// chunks sized [chunkSize]. The eager check is limited to [chunkSize];
/// everything else is produced while the returned iterable is consumed.
Iterable<List<int>> writeHtmlArchive(HtmlIr ir, {required int chunkSize}) {
  return rechunk(_htmlParts(ir), chunkSize);
}

Iterable<List<int>> _htmlParts(HtmlIr ir) sync* {
  final head = StringBuffer()
    ..write('<!doctype html>\n')
    ..write('<html lang="zh-CN">\n')
    ..write('<head>\n')
    ..write('<meta charset="utf-8">\n')
    ..write(
      '<meta name="viewport" content="width=device-width, initial-scale=1">\n',
    )
    ..write('<meta http-equiv="Content-Security-Policy" content="$_csp">\n')
    ..write('<title>${escapeXmlText(ir.title, 'HTML标题')}</title>\n')
    ..write('<style>\n')
    ..write(_css)
    ..write('</head>\n')
    ..write('<body>\n')
    ..write('<main class="document">\n')
    ..write(
      '<header class="document-header">'
      '<h1 class="document-title">${escapeXmlText(ir.title, 'HTML标题')}</h1>'
      '</header>\n',
    );
  yield _utf8(head.toString());

  for (final block in ir.blocks) {
    switch (block) {
      case HtmlHeadingBlock(:final text, :final level):
        if (level < 1 || level > 6) {
          throw const DocumentWriteException('HTML标题级别必须在1至6之间');
        }
        yield _utf8('<h$level>${escapeXmlText(text, 'HTML标题文本')}</h$level>\n');
      case HtmlParagraphBlock(:final text):
        yield _utf8('<p>${escapeXmlText(text, 'HTML段落文本')}</p>\n');
      case HtmlListBlock(:final items, :final ordered):
        final tag = ordered ? 'ol' : 'ul';
        yield _utf8('<$tag>\n');
        for (final item in items) {
          // One item per slice; a long list is never assembled into one
          // string.
          yield _utf8('<li>${escapeXmlText(item, 'HTML列表项')}</li>\n');
        }
        yield _utf8('</$tag>\n');
    }
  }

  yield _utf8('</main>\n</body>\n</html>\n');
}

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));
