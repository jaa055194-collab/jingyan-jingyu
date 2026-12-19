// Measures generation time, output size and per-scenario RSS for the D0
// samples and bounded stress inputs. Each scenario runs in a fresh child
// process so peak RSS is attributable to that scenario alone.
//
//   dart run tool/bench.dart [evidence-dir] [output-json]
//   dart compile exe tool/bench.dart -o build/d0_bench.exe
//   build/d0_bench.exe [evidence-dir] [output-json]
//
// The evidence dir defaults to apps/client_flutter/evidence/r3/batch0/D0; the
// output defaults to <evidence-dir>/bench-<vm|aot>.json.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_documents/jingyu_documents.dart';

class _Timing {
  _Timing(this.ms, this.bytes, this.sha256);
  final double ms;
  final int bytes;
  final String sha256;
}

Future<_Timing> _writeOnce(
  DocumentIr ir, {
  DocumentCancelToken? cancel,
  int chunkSize = 65536,
}) async {
  final watch = Stopwatch()..start();
  final builder = BytesBuilder(copy: false);
  await for (final chunk in writeDocument(
    ir,
    cancel: cancel,
    chunkSize: chunkSize,
  )) {
    builder.add(chunk);
  }
  watch.stop();
  final bytes = builder.takeBytes();
  return _Timing(
    watch.elapsedMicroseconds / 1000.0,
    bytes.length,
    sha256.convert(bytes).toString(),
  );
}

double _median(List<double> values) {
  final sorted = [...values]..sort();
  return sorted[sorted.length ~/ 2];
}

DocumentIr _load(Object? json) => validateDocumentIr(json);

Map<String, Object?> _stressJson(String kind) {
  switch (kind) {
    case 'docx':
      return {
        'schemaVersion': 1,
        'kind': 'docx',
        'title': 'R3 D0 压力样例：${'中文长段落' * 5}',
        'paragraphs': [
          for (var i = 0; i < 2000; i++)
            {
              'text': '第$i段 ${'鲸言鲸语离线文档引擎中文长段落' * 30}',
              'style': i % 17 == 0
                  ? 'heading1'
                  : (i % 11 == 0 ? 'bullet' : 'body'),
            },
        ],
      };
    case 'xlsx':
      return {
        'schemaVersion': 1,
        'kind': 'xlsx',
        'sheets': [
          for (var s = 0; s < 16; s++)
            {
              'name': '表$s',
              'rows': [
                [for (var c = 0; c < 10; c++) '列$c'],
                for (var r = 1; r < 500; r++)
                  [
                    '行$r-文本-${'数据' * 5}',
                    r,
                    r * 1.5,
                    '001$r',
                    '=文本$r',
                    '单元格 $s/$r',
                    '奇偶${r % 2}',
                    '末列${r * 2}',
                    '中文内容${'甲' * 10}',
                    r % 97,
                  ],
              ],
            },
        ],
      };
    case 'pptx':
      return {
        'schemaVersion': 1,
        'kind': 'pptx',
        'slides': [
          for (var s = 0; s < 100; s++)
            {
              'title': '第${s + 1}页 中文标题与要点',
              'bullets': [
                for (var b = 0; b < 50; b++)
                  '要点${b + 1}：流式生成、取消与内存有界，中文内容保持可编辑。',
              ],
            },
        ],
      };
    case 'html':
      return {
        'schemaVersion': 1,
        'kind': 'html',
        'title': 'D0 HTML 压力样例',
        'blocks': [
          for (var i = 0; i < 2000; i++)
            {
              'type': 'paragraph',
              'text': '第$i段：${'受限块结构与转义文本 <&> ' * 8}',
            },
        ],
      };
    case 'markdown':
      return {
        'schemaVersion': 1,
        'kind': 'markdown',
        'text':
            '# 压力样例\n\n${'中文与 ASCII 原文保留 original text 1234567890\n' * 30000}',
      };
  }
  throw ArgumentError('unknown scenario $kind');
}

String _childScenario(String scenario, Directory evidenceDir) {
  switch (scenario) {
    case 'sample-docx':
    case 'sample-xlsx':
    case 'sample-pptx':
    case 'sample-html':
    case 'sample-markdown':
      final format = scenario.substring('sample-'.length);
      final input = File('${evidenceDir.path}/inputs/$format.json');
      return input.readAsStringSync();
    case 'stress-docx':
      return jsonEncode(_stressJson('docx'));
    case 'stress-xlsx':
      return jsonEncode(_stressJson('xlsx'));
    case 'stress-pptx':
      return jsonEncode(_stressJson('pptx'));
    case 'stress-html':
      return jsonEncode(_stressJson('html'));
    case 'stress-markdown':
      return jsonEncode(_stressJson('markdown'));
  }
  throw ArgumentError('unknown scenario $scenario');
}

Future<Map<String, Object?>> _runChild(
  String scenario,
  Directory evidenceDir,
) async {
  final rssBefore = ProcessInfo.currentRss;
  final maxRssBefore = ProcessInfo.maxRss;
  if (scenario == 'cancel-docx-stream' || scenario == 'cancel-xlsx-stream') {
    final kind = scenario.contains('docx') ? 'docx' : 'xlsx';
    final ir = _load(_stressJson(kind));
    final cancel = DocumentCancelToken();
    final watch = Stopwatch()..start();
    var chunks = 0;
    var bytes = 0;
    var threw = false;
    try {
      await for (final chunk in writeDocument(
        ir,
        cancel: cancel,
        chunkSize: 4096,
      )) {
        chunks++;
        bytes += chunk.length;
        if (chunks == 1) cancel.cancel();
      }
    } on DocumentCancelledException {
      threw = true;
    }
    watch.stop();
    return {
      'scenario': scenario,
      'kind': 'cancellation',
      'chunkSize': 4096,
      'cancelAfterChunks': 1,
      'chunksReceived': chunks,
      'bytesReceived': bytes,
      'threwDocumentCancelledException': threw,
      'msToObserveCancellation': watch.elapsedMicroseconds / 1000.0,
      'rssBeforeBytes': rssBefore,
      'rssAfterBytes': ProcessInfo.currentRss,
      'processMaxRssBytes': ProcessInfo.maxRss,
    };
  }
  if (scenario == 'cancel-before-start') {
    final ir = _load(_stressJson('docx'));
    final cancel = DocumentCancelToken()..cancel();
    var threw = false;
    try {
      await for (final _ in writeDocument(ir, cancel: cancel)) {}
    } on DocumentCancelledException {
      threw = true;
    }
    return {
      'scenario': scenario,
      'kind': 'cancellation',
      'threwDocumentCancelledException': threw,
      'rssBeforeBytes': rssBefore,
      'rssAfterBytes': ProcessInfo.currentRss,
      'processMaxRssBytes': ProcessInfo.maxRss,
    };
  }
  final ir = _load(jsonDecode(_childScenario(scenario, evidenceDir)));
  final iterations = scenario.startsWith('stress-')
      ? (scenario == 'stress-markdown' ? 3 : 3)
      : 5;
  for (var i = 0; i < 1; i++) {
    await _writeOnce(ir);
  }
  final rssAfterWarmup = ProcessInfo.currentRss;
  final timings = <_Timing>[];
  for (var i = 0; i < iterations; i++) {
    timings.add(await _writeOnce(ir));
  }
  final times = timings.map((t) => t.ms).toList();
  final last = timings.last;
  return {
    'scenario': scenario,
    'kind': 'write',
    'iterations': iterations,
    'minMs': times.reduce((a, b) => a < b ? a : b),
    'medianMs': _median(times),
    'maxMs': times.reduce((a, b) => a > b ? a : b),
    'outputBytes': last.bytes,
    'sha256': last.sha256,
    'deterministicAcrossRuns': timings.every((t) => t.sha256 == last.sha256),
    'rssBeforeBytes': rssBefore,
    'rssAfterWarmupBytes': rssAfterWarmup,
    'rssAfterBytes': ProcessInfo.currentRss,
    'processMaxRssBytes': ProcessInfo.maxRss,
    'rssAfterWarmupMinusBeforeBytes': rssAfterWarmup - rssBefore,
    'rssDeltaFromWarmupBytes': ProcessInfo.currentRss - rssAfterWarmup,
    'maxRssAboveBeforeBytes': ProcessInfo.maxRss - maxRssBefore,
  };
}

Future<void> main(List<String> args) async {
  final childIndex = args.indexOf('--child');
  final childScenarioName =
      childIndex >= 0 && childIndex + 1 < args.length ? args[childIndex + 1] : null;
  final positional = [...args];
  var unit = 'R3/D0';
  final unitIndex = positional.indexOf('--unit');
  if (unitIndex >= 0 && unitIndex + 1 < positional.length) {
    unit = positional[unitIndex + 1];
    positional.removeRange(unitIndex, unitIndex + 2);
  }
  if (childIndex >= 0) {
    positional.removeRange(
      childIndex,
      childIndex + 2 > positional.length ? positional.length : childIndex + 2,
    );
  }
  final evidenceDir = Directory(
    positional.isNotEmpty
        ? positional[0]
        : '../../apps/client_flutter/evidence/r3/batch0/D0',
  );
  final isAot = !Platform.executable.toLowerCase().endsWith('dart.exe');
  final runtime = isAot ? 'aot' : 'vm';

  if (childScenarioName != null) {
    final result = await _runChild(childScenarioName, evidenceDir);
    stdout.writeln(jsonEncode(result));
    return;
  }

  final outputFile = File(
    positional.length > 1 ? positional[1] : '${evidenceDir.path}/bench-$runtime.json',
  );
  final scenarios = [
    'sample-docx',
    'sample-xlsx',
    'sample-pptx',
    'sample-html',
    'sample-markdown',
    'stress-docx',
    'stress-xlsx',
    'stress-pptx',
    'stress-html',
    'stress-markdown',
    'cancel-docx-stream',
    'cancel-xlsx-stream',
    'cancel-before-start',
  ];
  List<String> childCommand(String scenario) => isAot
      ? [Platform.executable, '--child', scenario, evidenceDir.path]
      : [
          Platform.executable,
          'run',
          Platform.script.toFilePath(),
          '--child',
          scenario,
          evidenceDir.path,
        ];

  final results = <Map<String, Object?>>[];
  for (final scenario in scenarios) {
    final command = childCommand(scenario);
    final run = await Process.run(
      command.first,
      command.sublist(1),
      workingDirectory: Directory.current.path,
    );
    if (run.exitCode != 0) {
      stderr.writeln('scenario $scenario failed (exit ${run.exitCode})');
      stderr.writeln(run.stdout);
      stderr.writeln(run.stderr);
      exitCode = 1;
      return;
    }
    final lines = (run.stdout as String)
        .trim()
        .split('\n')
        .where((line) => line.trim().startsWith('{'));
    if (lines.isEmpty) {
      stderr.writeln('scenario $scenario produced no JSON: ${run.stdout}');
      exitCode = 1;
      return;
    }
    results.add(jsonDecode(lines.last) as Map<String, Object?>);
  }

  final report = {
    'unit': unit,
    'runtime': runtime,
    'dartVersion': Platform.version,
    'os': Platform.operatingSystem,
    'osVersion': Platform.operatingSystemVersion,
    'processors': Platform.numberOfProcessors,
    'measurement': 'Each scenario runs in a fresh child process; RSS is that '
        'child process process-wide value (Windows ProcessInfo). '
        'Times are Stopwatch wall-clock on this machine, not device measurements.',
    'scenarios': results,
  };
  outputFile.parent.createSync(recursive: true);
  outputFile.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  stdout.writeln('wrote ${outputFile.path} runtime=$runtime');
  for (final entry in results) {
    if (entry['kind'] == 'write') {
      stdout.writeln(
        '${entry['scenario']}: median=${(entry['medianMs'] as num).toStringAsFixed(2)}ms '
        'bytes=${entry['outputBytes']} maxRss=${entry['processMaxRssBytes']} '
        'deterministic=${entry['deterministicAcrossRuns']}',
      );
    } else {
      stdout.writeln('${entry['scenario']}: ${jsonEncode(entry)}');
    }
  }
}
