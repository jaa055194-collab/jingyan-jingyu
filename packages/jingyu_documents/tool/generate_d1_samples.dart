// Generates the deterministic D1 five-format samples, manifest and budget
// evidence used by the Office / LibreOffice interop run.
//
// Run from packages/jingyu_documents:
//   dart run tool/generate_d1_samples.dart [evidence-output-dir]
//
// The default output is apps/client_flutter/evidence/r3/batch1/D1.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_documents/jingyu_documents.dart';

Map<String, Object?> _docxSample() => {
      'schemaVersion': 1,
      'kind': 'docx',
      'title': '鲸言鲸语 R3 D1 文档引擎样件 <复核> & 互开',
      'paragraphs': [
        {'text': '一、生成与预算', 'style': 'heading1'},
        {
          'text': 'D1 在 D0 的 IR、流式 ZIP 与最小 OOXML 写入器之上加入总量预算：'
              '总单元格、总文本、输出字节与写时间；超限以受控异常拒绝，不产出完整文件。',
          'style': 'body',
        },
        {
          'text': '第一行：段内换行现在写成 <w:br/>，Word 与 LibreOffice 均可见。\n'
              '第二行：中文长段落、特殊字符 <&> 与前后空格  按原文保留。',
          'style': 'body',
        },
        {
          'text': '本段用于跨页与长中文检查：'
              '${'鲸言鲸语的本地文档引擎以同一份 Dart 代码在 Windows 与 Android 运行，'
                  '标题、编号列表、正文在修改再保存之后仍保持可编辑结构。' * 8}',
          'style': 'body',
        },
        {'text': '标题与一级标题使用真实 Word 样式。', 'style': 'bullet'},
        {'text': '列表项可在 Office / LibreOffice 中继续增删。', 'style': 'bullet'},
        {'text': '二、互开要求', 'style': 'heading1'},
        {'text': 'Office 与 LibreOffice 打开、修改再保存后，语义读回保持一致。', 'style': 'body'},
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
            ['前导符号文本', '小刚', 0.5, '+7 与 -9 与 @文本'],
            ['合计', '', {'formula': 'SUM(C2:C4)'}, ''],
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
        {
          'name': '只读说明',
          'rows': [
            ['类型', '含义'],
            ['001', '前导零保持字符串'],
            ['=1+1', '等号开头仍是字符串'],
            ['显式公式', '只有 formula 对象才写成 <f>'],
          ],
        },
      ],
    };

Map<String, Object?> _pptxSample() => {
      'schemaVersion': 1,
      'kind': 'pptx',
      'slides': [
        {
          'title': '鲸言鲸语 R3 D1 文档引擎样件',
          'bullets': [
            '五格式：DOCX / XLSX / PPTX / HTML / Markdown',
            '共享纯 Dart 实现，VM 与 Windows AOT 同源',
            '样件可重复生成并校验 SHA-256',
          ],
        },
        {
          'title': '预算与安全边界',
          'bullets': [
            '总单元格 ≤ 100,000；总文本 ≤ 2,000,000 code units',
            '输出 ≤ 16 MiB；写时间默认 5 s 软预算',
            'HTML 仅受限块结构，不执行脚本或外链',
          ],
        },
        {
          'title': '互开检查',
          'bullets': [
            'Word / Excel / PowerPoint 打开、修改再保存',
            'Writer / Calc / Impress 打开、修改再保存',
            '公式、前导零、等号文本与多表语义保持一致',
          ],
        },
        {
          'title': '下一步',
          'bullets': [
            'D2 文档申请、审批、落库与事务发布',
            'Android 设备实测后收紧时间与内存预算',
          ],
        },
      ],
    };

Map<String, Object?> _htmlSample() => {
      'schemaVersion': 1,
      'kind': 'html',
      'title': 'D1 周报草稿 <内部>',
      'blocks': [
        {'type': 'heading', 'text': '本周进展', 'level': 1},
        {
          'type': 'paragraph',
          'text': '第一行：总量预算已接入生成路径。\n'
              '第二行：<script>alert(1)</script> 只作为文本显示。',
        },
        {
          'type': 'list',
          'ordered': false,
          'items': ['生成预算与拒绝路径', '五格式样件与摘要', 'Office / LibreOffice 互开'],
        },
        {'type': 'heading', 'text': '下周计划', 'level': 2},
        {
          'type': 'list',
          'ordered': true,
          'items': ['安全读取器合并', 'Android AOT 复核'],
        },
      ],
    };

Map<String, Object?> _markdownSample() => {
      'schemaVersion': 1,
      'kind': 'markdown',
      'text': '# 鲸言鲸语 R3 D1 文档引擎样件\n\n'
          '- 五格式：DOCX / XLSX / PPTX / HTML / Markdown\n'
          '- 原文逐字节保留，包括中文、空行与行尾空格  \n'
          '  ——续行与特殊字符 <&>\n\n'
          '## 预算\n\n'
          '1. 总单元格 100,000\n'
          '2. 输出 16 MiB / 写时间 5 s\n',
    };

String _hex(List<int> bytes) => sha256.convert(bytes).toString();

Future<List<int>> _collect(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

String _prettyJson(Object? value) =>
    '${const JsonEncoder.withIndent('  ').convert(value)}\n';

Future<void> main(List<String> args) async {
  final outDir = Directory(
    args.isNotEmpty
        ? args.first
        : '../../apps/client_flutter/evidence/r3/batch1/D1',
  );
  final samplesDir = Directory('${outDir.path}/samples')
    ..createSync(recursive: true);
  final inputsDir = Directory('${outDir.path}/inputs')
    ..createSync(recursive: true);

  final samples = <(String, String, Map<String, Object?>)>[
    ('docx', 'sample.docx', _docxSample()),
    ('xlsx', 'sample.xlsx', _xlsxSample()),
    ('pptx', 'sample.pptx', _pptxSample()),
    ('html', 'sample.html', _htmlSample()),
    ('markdown', 'sample.md', _markdownSample()),
  ];

  final entries = <Map<String, Object?>>[];
  for (final (format, filename, json) in samples) {
    File('${inputsDir.path}/$format.json').writeAsStringSync(_prettyJson(json));
    final ir = validateDocumentIr(json);
    enforceDocumentBudgets(ir);
    final bytes = await _collect(writeDocument(ir));
    File('${samplesDir.path}/$filename').writeAsBytesSync(bytes);
    final again = await _collect(writeDocument(validateDocumentIr(json)));
    if (!_bytesEqual(bytes, again)) {
      throw StateError('$format output is not deterministic');
    }
    final estimate = estimateDocument(ir);
    final usage = measureDocumentUsage(ir);
    final preview = buildPreviewModel(ir);
    entries.add({
      'format': format,
      'kind': ir.kind,
      'file': 'samples/$filename',
      'input': 'inputs/$format.json',
      'bytes': bytes.length,
      'sha256': _hex(bytes),
      'deterministic': true,
      'usage': {
        'totalCells': usage.totalCells,
        'totalTextCodeUnits': usage.totalTextCodeUnits,
      },
      'budgets': {
        'maxTotalCells': kMaxDocumentCells,
        'maxTotalTextCodeUnits': kMaxDocumentTextCodeUnits,
        'maxOutputBytes': kMaxDocumentOutputBytes,
        'writeTimeBudgetMs': kDefaultWriteTimeBudget.inMilliseconds,
        'withinOutputBudget': bytes.length <= kMaxDocumentOutputBytes,
      },
      'estimate': {
        'estimatedBytes': estimate.estimatedBytes,
        'upperBoundBytes': estimate.upperBoundBytes,
        'exact': estimate.exact,
        'withinUpperBound': bytes.length <= estimate.upperBoundBytes,
      },
      'previewKeys': preview.keys.toList(),
    });
  }

  final manifest = {
    'schemaVersion': 1,
    'unit': 'R3/D1',
    'evidenceDir': 'apps/client_flutter/evidence/r3/batch1/D1',
    'generator': 'packages/jingyu_documents/tool/generate_d1_samples.dart',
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
