// Scratch feasibility probe: archive 4.7.1 ZIP encode/decode with Chinese
// UTF-8 content, buffered and streaming encoders, timing and process RSS.
// Builds and runs on the Dart VM and as a Windows AOT executable.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';

Future<void> main() async {
  final rssBefore = ProcessInfo.currentRss;
  final sw = Stopwatch()..start();

  final entries = <String, String>{
    '[Content_Types].xml':
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>',
    'word/document.xml':
        '<w:document><w:body><w:p><w:r><w:t>项目汇报 &lt;Q4&gt; &amp; 风险</w:t></w:r></w:p></w:body></w:document>',
    'docProps/core.xml':
        '<cp:coreProperties><dc:title>中文标题</dc:title></cp:coreProperties>',
    '中文名称.txt': '中文内容，含符号 <&> 与换行\n第二行',
  };

  final archive = Archive();
  for (final entry in entries.entries) {
    final bytes = utf8.encode(entry.value);
    archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
  }

  // Buffered encoder (default level = bestSpeed).
  final encodeSw = Stopwatch()..start();
  final buffered = ZipEncoder().encodeBytes(archive, level: 6);
  final encodeMs = encodeSw.elapsedMilliseconds;

  // Streaming encoder (zipCodec.encoder is a StreamTransformer).
  final streamSw = Stopwatch()..start();
  final streamed = <int>[];
  await Stream<ArchiveFile>.fromIterable(archive.files)
      .transform(const ZipCodec(level: 6).encoder)
      .forEach(streamed.addAll);
  final streamMs = streamSw.elapsedMilliseconds;

  // Round-trip both encoder outputs through the decoder.
  final decodeSw = Stopwatch()..start();
  String? mismatch;
  bool sameEntries(Archive archive) {
    final texts = <String, String>{};
    for (final file in archive) {
      if (file.isFile) texts[file.name] = utf8.decode(file.content as List<int>);
    }
    if (texts.length != entries.length) return false;
    for (final entry in entries.entries) {
      if (texts[entry.key] != entry.value) return false;
    }
    return true;
  }

  final decoded = ZipDecoder().decodeBytes(buffered);
  final bufferedRoundTripOk = sameEntries(decoded);
  final decodedStreamed = ZipDecoder().decodeBytes(streamed);
  final streamedRoundTripOk = sameEntries(decodedStreamed);
  final decodeMs = decodeSw.elapsedMilliseconds;
  final rssAfter = ProcessInfo.currentRss;

  // Warm (post-JIT) timing for the buffered encoder.
  final warmSw = Stopwatch()..start();
  for (var i = 0; i < 20; i++) {
    ZipEncoder().encodeBytes(archive, level: 6);
  }
  final warmEncode20Ms = warmSw.elapsedMilliseconds;

  var roundTripOk = bufferedRoundTripOk;
  final streamMatches = streamed.length == buffered.length;
  for (var i = 0; i < streamed.length && streamMatches; i++) {
    if (streamed[i] != buffered[i]) {
      break;
    }
  }

  final result = <String, Object?>{
    'runtime': Platform.isWindows ? 'windows' : Platform.operatingSystem,
    'mode': const bool.fromEnvironment('dart.vm.product') ? 'aot' : 'vm',
    'archiveVersion': '4.7.1',
    'entryCount': entries.length,
    'bufferedBytes': buffered.length,
    'streamedBytes': streamed.length,
    'streamedEqualsBuffered': streamMatches,
    'encodeMs': encodeMs,
    'streamMs': streamMs,
    'decodeMs': decodeMs,
    'totalMs': sw.elapsedMilliseconds,
    'roundTripOk': roundTripOk,
    'bufferedRoundTripOk': bufferedRoundTripOk,
    'streamedRoundTripOk': streamedRoundTripOk,
    'warmEncode20Ms': warmEncode20Ms,
    'rssBefore': rssBefore,
    'rssAfter': rssAfter,
    'rssDelta': rssAfter - rssBefore,
    'sfx': buffered.length >= 4 && buffered[0] == 0x50 && buffered[1] == 0x4b,
  };
  stdout.writeln(jsonEncode(result));
}
