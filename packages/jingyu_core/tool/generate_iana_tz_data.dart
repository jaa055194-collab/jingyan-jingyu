/// Development-only generator for `lib/src/time/iana_tz_data.dart`.
///
/// Source of truth: the `timezone` pub package (BSD-3-Clause), whose
/// `lib/data/latest_all.tzf` embeds the IANA Time Zone Database (public
/// domain). The generated Dart constants are self-contained: the runtime
/// resolver never reads files, never uses `dart:io` and never touches the
/// network, so the same code runs in a pure Dart host and inside the Android
/// Flutter embedding.
///
/// Usage (from `packages/jingyu_core`):
///
/// ```sh
/// dart pub get
/// dart run tool/generate_iana_tz_data.dart
/// ```
///
/// The covered window is [1970-01-01, 2038-01-01). Transitions outside that
/// window are dropped and the offset in effect at 1970-01-01 becomes the
/// zone's initial offset. Instants outside the window resolve to `null`
/// (unknown) instead of being extrapolated from stale rules.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:timezone/timezone.dart';

const _startYear = 1970;
const _endYear = 2038;
const _output = 'lib/src/time/iana_tz_data.dart';

/// Corrections for zones where the `timezone` package's pre-built tzf loses a
/// transition that the IANA source has.
///
/// * `Antarctica/Rothera` — IANA tzdb: `Zone Antarctica/Rothera 0 - -00
///   1976 Dec 1 0:00 -03`. The package's `latest_all.tzf` (0.11.2) turns the
///   initial `-00:00` type into `-03:00` from the minTime sentinel and drops
///   the 1976-12-01 transition entirely, so 1970–1976 resolves to -03:00
///   instead of 0. The tzdb values are restored here; verified against Python
///   `zoneinfo` (tzdata 2026.5) at every 1970–2037 instant and boundary.
final Map<String, ({int initial, List<(DateTime, int)> transitions})>
_zoneCorrections = {
  'Antarctica/Rothera': (
    initial: 0,
    transitions: [(DateTime.utc(1976, 12, 1), -10800)],
  ),
};

Future<void> main() async {
  final packageUri = Uri.parse('package:timezone/data/latest_all.tzf');
  final resolved = await Isolate.resolvePackageUri(packageUri);
  if (resolved == null) {
    throw StateError('Cannot resolve $packageUri; run dart pub get first');
  }
  final tzfPath = resolved.toFilePath();
  final version = _versionText(tzfPath);
  if (version == null) {
    throw StateError('Cannot read the tzdb version next to $tzfPath');
  }
  final bytes = await File(tzfPath).readAsBytes();
  initializeDatabase(bytes);
  final startMs = DateTime.utc(_startYear).millisecondsSinceEpoch;
  final endMs = DateTime.utc(_endYear).millisecondsSinceEpoch;
  final locations = timeZoneDatabase.locations.values.toList()
    ..sort((a, b) => a.name.compareTo(b.name));

  final out = BytesBuilder();
  final names = <String>[];
  var transitions = 0;
  for (final location in locations) {
    names.add(location.name);
    final correction = _zoneCorrections[location.name];
    final initial =
        correction?.initial ??
        location.lookupTimeZone(startMs).timeZone.offset.inSeconds;
    final selected = <(int, int)>[];
    if (correction != null) {
      for (final (at, offset) in correction.transitions) {
        final atSeconds = at.millisecondsSinceEpoch ~/ 1000;
        if (atSeconds < startMs ~/ 1000 || atSeconds >= endMs ~/ 1000) {
          continue;
        }
        selected.add((atSeconds, offset));
      }
    } else {
      for (var i = 0; i < location.transitionAt.length; i++) {
        final at = location.transitionAt[i];
        if (at < startMs || at >= endMs) continue;
        selected.add((
          at ~/ 1000,
          location.zones[location.transitionZone[i]].offset.inSeconds,
        ));
      }
    }
    _writeZigZag(out, initial);
    _writeVarInt(out, selected.length);
    var previous = startMs ~/ 1000;
    for (final (atSeconds, offset) in selected) {
      _writeVarInt(out, atSeconds - previous);
      _writeZigZag(out, offset);
      previous = atSeconds;
      transitions++;
    }
  }

  final encoded = base64.encode(out.toBytes());
  final lines = <String>[
    '// GENERATED FILE — do not edit by hand.',
    '//',
    '// Regenerate with: dart run tool/generate_iana_tz_data.dart',
    '//',
    '// Data: IANA Time Zone Database (public domain), embedded by the',
    '// `timezone` package 0.11.2 (BSD-3-Clause) as latest_all.tzf.',
    '// Layout per zone, in ianaTzZoneNames order, unsigned LEB128 varints:',
    '//   zigzag(initialOffsetSeconds), transitionCount, then per transition',
    '//   varint(deltaSecondsFromPreviousTransition), zigzag(offsetSeconds).',
    '// The first delta is measured from 1970-01-01T00:00:00Z.',
    'library;',
    '',
    "/// IANA database version pinned by this file.",
    "const String ianaTzDataVersion = '$version';",
    '',
    '/// Inclusive lower bound of the covered window.',
    'const int ianaTzDataStartYear = $_startYear;',
    '',
    '/// Exclusive upper bound of the covered window.',
    'const int ianaTzDataEndYear = $_endYear;',
    '',
    '/// Sorted zone ids (canonical zones and aliases).',
    'const List<String> ianaTzZoneNames = <String>[',
    for (final name in names) "  '$name',",
    '];',
    '',
    '/// Base64 of the packed transition table.',
    'const String ianaTzPackedData =',
  ];
  for (var i = 0; i < encoded.length; i += 96) {
    final end = i + 96 > encoded.length ? encoded.length : i + 96;
    final chunk = encoded.substring(i, end);
    lines.add("    '$chunk'");
  }
  lines[lines.length - 1] = '${lines.last};';
  lines.add('');
  final file = File(_output);
  await file.writeAsString('${lines.join('\n')}\n');
  stdout.writeln(
    'Wrote $_output: ${names.length} zones, $transitions transitions, '
    '${out.length} bytes packed, tzdb $version.',
  );
}

/// The tzdb version is read from the package's own generated header so it can
/// never drift from the data that is actually embedded.
String? _versionText(String tzfPath) {
  try {
    final latest = File('${File(tzfPath).parent.path}/latest.dart');
    if (!latest.existsSync()) return null;
    final match = RegExp(
      r'Timezone data version:\s*(\S+)',
    ).firstMatch(latest.readAsStringSync());
    return match?.group(1);
  } on Object {
    return null;
  }
}

void _writeVarInt(BytesBuilder out, int value) {
  var rest = value;
  while (rest >= 0x80) {
    out.addByte((rest & 0x7f) | 0x80);
    rest >>= 7;
  }
  out.addByte(rest);
}

void _writeZigZag(BytesBuilder out, int value) =>
    _writeVarInt(out, (value << 1) ^ (value >> 63));
