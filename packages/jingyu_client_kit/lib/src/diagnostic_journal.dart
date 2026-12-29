import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// An encrypted device journal holds several isolated host/account partitions.
/// Unbound events remain local for their entire lifetime, even after sign-in.
/// Only [pending] results may cross the wire, never a journal snapshot.
final class DiagnosticJournal {
  DiagnosticJournal({required this.clock});

  static const capacity = 256;
  static const retention = Duration(days: 7);
  static final _scopePattern = RegExp(r'^[a-f0-9]{64}$');

  final Clock clock;
  final List<_Entry> _entries = [];
  bool recording = true;
  bool automatic = true;
  int get length => _entries.length;

  static String scopeFor(Uri host, String account) => sha256
      .convert(utf8.encode(jsonEncode([host.origin, account])))
      .toString();

  /// Invalid preferences are not consent. Never reset a corrupt or unreadable
  /// record to the first-run defaults.
  void restore(Map<String, Object?>? data) {
    if (data == null) return;
    final rows = data['events'];
    if (data['recording'] is! bool ||
        data['automatic'] is! bool ||
        rows is! List ||
        rows.length > capacity) {
      throw const FormatException('Invalid diagnostics settings');
    }
    recording = data['recording'] as bool;
    automatic = data['automatic'] as bool;
    _entries.clear();
    for (final row in rows) {
      if (row is! Map || row['sent'] is! bool) continue;
      final scope = row['scope'];
      if (scope != null &&
          (scope is! String || !_scopePattern.hasMatch(scope))) {
        continue;
      }
      final event = ClientDiagnosticEvent.tryParse(row['event']);
      if (event != null) {
        _entries.add(_Entry(scope as String?, event, row['sent'] as bool));
      }
    }
    prune();
  }

  Map<String, Object?> snapshot() => {
    'recording': recording,
    'automatic': automatic,
    'events': [
      for (final entry in _entries)
        {
          'scope': entry.scope,
          'event': entry.event.toJson(),
          'sent': entry.sent,
        },
    ],
  };

  Duration? get untilExpiry {
    if (_entries.isEmpty) return null;
    final earliest = _entries
        .map((e) => e.event.atMs)
        .reduce((a, b) => a < b ? a : b);
    final remaining =
        earliest +
        retention.inMilliseconds -
        clock.now().millisecondsSinceEpoch;
    return Duration(milliseconds: remaining > 0 ? remaining : 0);
  }

  bool prune() {
    final before = length;
    final now = clock.now().millisecondsSinceEpoch;
    _entries.removeWhere(
      (row) =>
          row.event.atMs <= now - retention.inMilliseconds ||
          row.event.atMs > now + const Duration(days: 1).inMilliseconds,
    );
    return length != before;
  }

  bool add(String? scope, ClientDiagnosticEvent event) {
    if (!recording ||
        (scope != null && !_scopePattern.hasMatch(scope)) ||
        ClientDiagnosticEvent.tryParse(event.toJson()) == null) {
      return false;
    }
    prune();
    // Bound write pressure when the same failing widget rebuilds repeatedly.
    for (final last in _entries.reversed) {
      final delta = event.atMs - last.event.atMs;
      if (last.scope == scope &&
          last.event.code == event.code &&
          last.event.location == event.location &&
          delta >= 0 &&
          delta < 1000) {
        return false;
      }
    }
    if (_entries.length == capacity) _entries.removeAt(0);
    _entries.add(_Entry(scope, event, false));
    return true;
  }

  List<ClientDiagnosticEvent> pending(String scope) {
    prune();
    return _entries
        .where((row) => row.scope == scope && !row.sent)
        .map((row) => row.event)
        .take(ClientDiagnosticEvent.maxEvents)
        .toList(growable: false);
  }

  /// A concurrent append or eviction must not acknowledge a newer event.
  void acknowledge(String scope, List<ClientDiagnosticEvent> sent) {
    final confirmed = Set<ClientDiagnosticEvent>.identity()..addAll(sent);
    for (final row in _entries) {
      if (row.scope == scope && confirmed.contains(row.event)) row.sent = true;
    }
  }
}

final class _Entry {
  _Entry(this.scope, this.event, this.sent);

  final String? scope;
  final ClientDiagnosticEvent event;
  bool sent;
}
