import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

const _docxMime =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
const _xlsxMime =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
const _pptxMime =
    'application/vnd.openxmlformats-officedocument.presentationml.presentation';

/// A bounded OOXML document received from a plugin page.
///
/// [bytes] are decoded locally from the bridge's base64 payload. No filesystem
/// path is accepted or retained; saving is always mediated by the host.
class PluginDocumentPayload {
  const PluginDocumentPayload({
    required this.name,
    required this.mime,
    required this.bytes,
    required this.previewTitle,
    required this.previewLines,
  });

  factory PluginDocumentPayload.fromBridgeParams(Map<String, Object?> params) {
    final name = params['name'];
    final mime = params['mime'];
    if (name is! String ||
        name.isEmpty ||
        name.trim() != name ||
        name.startsWith('.') ||
        name.contains('/') ||
        name.contains(r'\') ||
        name.contains(':') ||
        name.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw ArgumentError.value(name, 'name', '文档名必须是无路径的安全文件名');
    }
    if (mime is! String) {
      throw ArgumentError.value(mime, 'mime', '文档 MIME 必须是字符串');
    }
    final extension = switch (mime) {
      _docxMime => '.docx',
      _xlsxMime => '.xlsx',
      _pptxMime => '.pptx',
      _ => null,
    };
    if (extension == null ||
        name.length <= extension.length ||
        !name.toLowerCase().endsWith(extension)) {
      throw ArgumentError.value(mime, 'mime', 'MIME 与文档扩展名不匹配');
    }

    final encoded = params['dataBase64'];
    if (encoded is! String) {
      throw ArgumentError.value(encoded, 'dataBase64', '文档字节必须是 Base64 字符串');
    }
    final Uint8List decoded;
    try {
      decoded = base64Decode(encoded);
    } on FormatException {
      throw ArgumentError('文档 Base64 无效');
    }
    if (decoded.isEmpty || decoded.length > 40 * 1024) {
      throw ArgumentError.value(
        decoded.length,
        'dataBase64',
        '解码后的文档必须为 1..40 KiB',
      );
    }
    _validateOoxmlPackage(decoded, mime);

    final previewTitle = params['previewTitle'];
    if (previewTitle is! String || previewTitle.length > 256) {
      throw ArgumentError.value(
        previewTitle,
        'previewTitle',
        '预览标题不能超过 256 个字符',
      );
    }
    final rawLines = params['previewLines'];
    if (rawLines is! List || rawLines.length > 200) {
      throw ArgumentError.value(
        rawLines,
        'previewLines',
        '预览必须是至多 200 行的字符串列表',
      );
    }
    var totalLength = 0;
    final previewLines = <String>[];
    for (final line in rawLines) {
      if (line is! String) {
        throw ArgumentError('预览行必须是字符串');
      }
      totalLength += line.length;
      if (totalLength > 16000) {
        throw ArgumentError('预览文本总长度不能超过 16000 个字符');
      }
      previewLines.add(line);
    }

    return PluginDocumentPayload(
      name: name,
      mime: mime,
      bytes: decoded.asUnmodifiableView(),
      previewTitle: previewTitle,
      previewLines: List<String>.unmodifiable(previewLines),
    );
  }

  final String name;
  final String mime;
  final Uint8List bytes;
  final String previewTitle;
  final List<String> previewLines;
}

void _validateOoxmlPackage(Uint8List bytes, String mime) {
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } on Object {
    throw ArgumentError('文档不是有效的 OOXML ZIP 包');
  }
  if (archive.files.isEmpty || archive.files.length > 512) {
    throw ArgumentError('OOXML 包条目数必须为 1..512');
  }
  final names = <String>{};
  var totalSize = 0;
  for (final file in archive.files) {
    final name = file.name;
    if (name.startsWith('/') ||
        name.contains('\\') ||
        RegExp(r'^[A-Za-z]:').hasMatch(name) ||
        name.split('/').contains('..')) {
      throw ArgumentError('OOXML 包包含不安全路径');
    }
    if (file.isSymbolicLink) throw ArgumentError('OOXML 包不允许符号链接');
    if (!names.add(name.toLowerCase())) {
      throw ArgumentError('OOXML 包包含重复条目');
    }
    if (!file.isFile) continue;
    if (file.size > 16 * 1024 * 1024) {
      throw ArgumentError('OOXML 单条解压大小不能超过 16 MiB');
    }
    totalSize += file.size;
    if (totalSize > 64 * 1024 * 1024) {
      throw ArgumentError('OOXML 总解压大小不能超过 64 MiB');
    }
  }
  if (totalSize / bytes.length > 100) {
    throw ArgumentError('OOXML 包压缩比不能超过 100 倍');
  }
  final required = <String>{
    '[content_types].xml',
    '_rels/.rels',
    switch (mime) {
      _docxMime => 'word/document.xml',
      _xlsxMime => 'xl/workbook.xml',
      _pptxMime => 'ppt/presentation.xml',
      _ => throw ArgumentError('不支持的 OOXML MIME'),
    },
  };
  if (!names.containsAll(required)) {
    throw ArgumentError('OOXML 包缺少该格式必需的部件');
  }
}

typedef PluginDocumentSave = Future<bool> Function(
  PluginDocumentPayload document,
);
typedef PluginDocumentPresent = Future<bool> Function(
  PluginDocumentPayload document,
);
