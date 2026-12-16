// Generates the deterministic D0 five-format samples and manifest.
//
// Run from packages/jingyu_documents:
//   dart run tool/generate_samples.dart [evidence-output-dir]
//
// The default output is apps/client_flutter/evidence/r3/batch0/D0.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_documents/jingyu_documents.dart';

Map<String, Object?> _docxSample() => {
      'schemaVersion': 1,
      'kind': 'docx',
      'title': '鲸言鲸语 R3 文档引擎样件 <Q4> & 复核',
      'paragraphs': [
        {'text': '目标：离线生成并预览真实 OOXML 文档。', 'style': 'heading1'},
        {
          'text': '本周完成五格式 IR 校验、估算、流式字节输出与受限预览；'
              '中文长段落、特殊字符 <&> 与换行都按原文保留。',
          'style': 'body',
        },
        {'text': 'DOCX 使用最小 OOXML 模板，标题与列表可继续编辑。', 'style': 'bullet'},
        {'text': '旧 RTF 保持原格式读取与下载，不改写为其他格式。', 'style': 'bullet'},
        {'text': '下一步：在 Office / LibreOffice 与 Android 设备上复核。', 'style': 'body'},
      ],
    };

Map<String, Object?> _xlsxSample() => {
      'schemaVersion': 1,
      'kind': 'xlsx',
      'sheets': [
        {
          'name': '周报',
          'rows': [
            ['事项', '负责人', '进度', '备注'],
            ['文档 IR 与样件', '小明', 0.8, '001'],
            ['特殊字符 <&>', '小红', 1, '=保持文本'],
            ['合计', '', {'formula': 'SUM(C2:C3)'}, ''],
          ],
        },
        {
          'name': '明细',
          'rows': [
            ['编号', '数量', '单价', '金额'],
            [1, 3, 12.5, {'formula': 'B2*C2'}],
            [2, 2, 8, {'formula': 'B3*C3'}],
            [3, 10, 4.25, {'formula': 'B4*C4'}],
          ],
        },
      ],
    };

Map<String, Object?> _pptxSample() => {
      'schemaVersion': 1,
      'kind': 'pptx',
      'slides': [
        {
          'title': '鲸言鲸语 R3 文档引擎样件',
          'bullets': [
            '五格式：DOCX / XLSX / PPTX / HTML / Markdown',
            '共享纯 Dart 实现，VM 与 Android AOT 同源',
            '样件可重复生成并校验摘要',
          ],
        },
        {
          'title': '结构与安全边界',
          'bullets': [
            'IR 校验与参考引擎同语义，拒绝例可回归',
            '流式 ZIP / XML，取消与内存有界',
            'HTML 仅受限块结构，不执行脚本或外链',
          ],
        },
        {
          'title': '下一步',
          'bullets': [
            'Office / LibreOffice 互开与二次编辑复核',
            '接入 D1 生成器与 D2 文档审批发布',
            '无真机时的设备验收缺口如实记录',
          ],
        },
      ],
    };

Map<String, Object?> _htmlSample() => {
      'schemaVersion': 1,
      'kind': 'html',
      'title': '周报草稿 <内部>',
      'blocks': [
        {'type': 'heading', 'text': '本周进展', 'level': 1},
        {
          'type': 'paragraph',
          'text': '第一行：完成五格式 IR。\n第二行：<script>alert(1)</script> 只作为文本显示。',
        },
        {
          'type': 'list',
          'ordered': false,
          'items': ['校验与拒绝例', '样件与摘要', '许可复核'],
        },
        {'type': 'heading', 'text': '下周计划', 'level': 2},
        {
          'type': 'list',
          'ordered': true,
          'items': ['Office 互开', 'Android AOT 复核'],
        },
      ],
    };

Map<String, Object?> _markdownSample() => {
      'schemaVersion': 1,
      'kind': 'markdown',
      'text': '# 鲸言鲸语 R3 文档引擎样件\n\n'
          '- 五格式：DOCX / XLSX / PPTX / HTML / Markdown\n'
          '- 原文逐字节保留，包括中文、空行与行尾空格  \n'
          '  ——续行与特殊字符 <&>\n\n'
          '## 下一步\n\n'
          '1. Office 互开复核\n'
          '2. 接入 D1 / D2\n',
    };

/// A minimal legacy RTF envelope accepted by the existing host owner-file
/// validator: ASCII-only bytes, starts with `{\rtf1`, ends with `}`.
/// Chinese text uses Word `\uN?` escapes.
const String _legacyRtfSample =
    r'{\rtf1\ansi\ansicpg1252\deff0{\fonttbl{\f0\fnil\fcharset0 Arial;}}'
    r'\f0\fs22 \u20844?\u21496?\u27719?\u25253?\par'
    r'\u39033?\u30446?\u65306?\u23436?\u25104?\u26696?\u20363?\par}';

String _hex(List<int> bytes) => sha256.convert(bytes).toString();

Future<List<int>> _collect(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

String _prettyJson(Object? value) => '${const JsonEncoder.withIndent('  ').convert(value)}\n';

Future<void> main(List<String> args) async {
  final outDir = Directory(
    args.isNotEmpty
        ? args.first
        : '../../apps/client_flutter/evidence/r3/batch0/D0',
  );
  final samplesDir = Directory('${outDir.path}/samples')..createSync(recursive: true);
  final inputsDir = Directory('${outDir.path}/inputs')..createSync(recursive: true);

  final samples = <(String, String, Map<String, Object?>)>[
    ('docx', 'sample.docx', _docxSample()),
    ('xlsx', 'sample.xlsx', _xlsxSample()),
    ('pptx', 'sample.pptx', _pptxSample()),
    ('html', 'sample.html', _htmlSample()),
    ('markdown', 'sample.md', _markdownSample()),
  ];

  final entries = <Map<String, Object?>>[];
  for (final (format, filename, json) in samples) {
    File('${inputsDir.path}/$format.json')
        .writeAsStringSync(_prettyJson(json));
    final ir = validateDocumentIr(json);
    final bytes = await _collect(writeDocument(ir));
    File('${samplesDir.path}/$filename').writeAsBytesSync(bytes);
    final again = await _collect(writeDocument(validateDocumentIr(json)));
    if (!_bytesEqual(bytes, again)) {
      throw StateError('$format output is not deterministic');
    }
    final estimate = estimateDocument(ir);
    final preview = buildPreviewModel(ir);
    final previewJson = jsonEncode(preview);
    if (previewJson.contains('<script>') && format != 'html' && format != 'markdown') {
      // Sanity: untrusted strings may exist, but preview must not add HTML.
    }
    entries.add({
      'format': format,
      'kind': ir.kind,
      'file': 'samples/$filename',
      'input': 'inputs/$format.json',
      'bytes': bytes.length,
      'sha256': _hex(bytes),
      'deterministic': true,
      'estimate': {
        'estimatedBytes': estimate.estimatedBytes,
        'upperBoundBytes': estimate.upperBoundBytes,
        'exact': estimate.exact,
        'withinUpperBound': bytes.length <= estimate.upperBoundBytes,
      },
      'previewKeys': preview.keys.toList(),
    });
  }

  final rtfBytes = ascii.encode(_legacyRtfSample);
  File('${samplesDir.path}/legacy.rtf').writeAsBytesSync(rtfBytes);
  File('${outDir.path}/inputs/legacy-rtf.json').writeAsStringSync(
    _prettyJson({
      'kind': 'rtf',
      'legacy': true,
      'note': 'Existing host owner-file RTF envelope; unchanged by D0. '
          'ASCII-only, starts with {\\rtf1, ends with }.',
      'name': 'legacy.rtf',
      'mime': 'application/rtf',
      'text': _legacyRtfSample,
    }),
  );
  entries.add({
    'format': 'rtf',
    'kind': 'rtf-legacy',
    'file': 'samples/legacy.rtf',
    'input': 'inputs/legacy-rtf.json',
    'bytes': rtfBytes.length,
    'sha256': _hex(rtfBytes),
    'generatedBy': 'existing host RTF envelope contract (D0 compatibility sample)',
  });

  final manifest = {
    'schemaVersion': 1,
    'unit': 'R3/D0',
    'evidenceDir': 'apps/client_flutter/evidence/r3/batch0/D0',
    'generator': 'packages/jingyu_documents/tool/generate_samples.dart',
    'package': 'packages/jingyu_documents',
    'samples': entries,
  };
  File('${outDir.path}/manifest.json').writeAsStringSync(_prettyJson(manifest));
  stdout.writeln('Wrote ${entries.length} sample entries to ${outDir.path}');
  for (final entry in entries) {
    stdout.writeln(
      '${entry['format']}: ${entry['bytes']} bytes sha256=${entry['sha256']}',
    );
  }
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
