/// R3/A2 account-scoped verified file downloader with resume and cancellation.
///
/// Staging is a `.part` file plus an atomically replaced JSON ledger of verified
/// chunk digests. A chunk is flushed before its digest is committed; resume
/// re-hashes committed chunks and truncates uncommitted tails. Cancellation,
/// revocation, version changes, digest mismatches and account switches remove
/// staging so no partial bytes cross an account or authorization boundary.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../net/content_download_api.dart';
import '../net/host_connection.dart';

const _cancelledError = ContentDownloadException(
  ContentDownloadFailure.cancelled,
  'download cancelled',
);

/// Caller handle for one download; [cancel] aborts transport and removes staging.
final class ContentDownloadTask {
  ContentDownloadTask({
    required this.accountId,
    required this.refId,
    required this.future,
    required this.onCancel,
  });

  final String accountId;
  final String refId;
  final Future<File> future;
  final void Function() onCancel;
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    onCancel();
  }
}

final class _DownloadRun {
  _DownloadRun(this.accountId, this.refId);
  final String accountId;
  final String refId;
  bool cancelled = false;
  bool hasSlot = false;
  Completer<void>? slotWaiter;
  HostReadCancellation? _transport;

  void cancel() {
    cancelled = true;
    _transport?.cancel();
    final waiter = slotWaiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(_cancelledError);
    }
  }

  HostReadCancellation newTransport() {
    if (cancelled) {
      throw const ContentDownloadException(
        ContentDownloadFailure.cancelled,
        'download cancelled',
      );
    }
    final transport = HostReadCancellation();
    _transport = transport;
    return transport;
  }

  void clearTransport(HostReadCancellation transport) {
    if (identical(_transport, transport)) _transport = null;
  }
}

final class _ChunkRecord {
  const _ChunkRecord(this.offset, this.length, this.sha256);
  final int offset;
  final int length;
  final String sha256;

  Map<String, Object?> toJson() => {
    'offset': offset,
    'length': length,
    'sha256': sha256,
  };
}

/// Downloads authorized references into an account-scoped staging directory.
///
/// Completed files are content-addressed under
/// `<root>/<accountId>/<refId>/v<version>-<sha256>`. Only one account is active;
/// [switchAccount] cancels in-flight work and removes the previous account's
/// files. Completed files are staging for the active account, not a durable
/// offline license: a later source revocation stops the host from serving them.
class ContentDownloader {
  /// Per-service transfer pool. Queued and completed work releases this slot
  /// alongside the same-reference serialization tail.
  static const int maxConcurrentTransfers = 3;

  ContentDownloader({
    required this.root,
    required this.source,
    required String accountId,
    this.onVerifyRetained,
  }) : _activeAccountId = accountId {
    validateId(accountId, kind: 'account');
    if (!root.isAbsolute) {
      throw ArgumentError.value(root.path, 'root', 'must be absolute');
    }
  }

  final Directory root;
  final ContentDownloadSource source;

  /// Test/telemetry hook called after retained prefix verification on resume.
  final void Function(int verifiedBytes, int totalBytes)? onVerifyRetained;

  String _activeAccountId;
  bool _switching = false;
  Future<void>? _switchTail;
  final Set<_DownloadRun> _runs = {};
  final Map<_DownloadRun, Future<File>> _runFutures = {};
  final Map<String, Future<void>> _tails = {};
  final List<_DownloadRun> _slotWaiters = [];
  int _activeTransfers = 0;

  String get activeAccountId => _activeAccountId;

  /// Start (or join the serialized queue for) downloading [refId] for the active
  /// account. A second concurrent call for the same reference waits for the
  /// first; it never writes the same staging files in parallel.
  ContentDownloadTask start(
    String refId, {
    void Function(int received, int total)? onProgress,
  }) {
    try {
      validateId(refId, kind: 'content-ref');
      validateId(_activeAccountId, kind: 'account');
    } on FormatException {
      throw const ContentDownloadException(
        ContentDownloadFailure.invalid,
        'invalid download identity',
      );
    }
    final run = _DownloadRun(_activeAccountId, refId);
    if (_switching) {
      run.cancelled = true;
    }
    final key = '${run.accountId}\u0000${run.refId}';
    final previous = _tails[key];
    late final ContentDownloadTask task;
    final future = () async {
      if (previous != null) {
        try {
          await previous;
        } on Object {
          // The previous run already reported its own failure to its caller.
        }
      }
      return _executeWithSlot(run, onProgress);
    }();
    final tail = future.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _tails[key] = tail;
    _runs.add(run);
    _runFutures[run] = future;
    tail.whenComplete(() {
      _runs.remove(run);
      _runFutures.remove(run);
      if (identical(_tails[key], tail)) _tails.remove(key);
    }).ignore();
    task = ContentDownloadTask(
      accountId: run.accountId,
      refId: run.refId,
      future: future,
      onCancel: run.cancel,
    );
    future.ignore();
    return task;
  }

  /// Cancel every in-flight download for [refId] in the active account.
  void cancel(String refId) {
    for (final run in _runs.toList()) {
      if (run.accountId == _activeAccountId && run.refId == refId) {
        run.cancel();
      }
    }
  }

  /// Cancel the active account's work, wait for cleanup, delete its files, then
  /// make [accountId] active. No old-account staging or completed file remains.
  Future<void> switchAccount(String accountId) async {
    validateId(accountId, kind: 'account');
    final previous = _switchTail;
    final completer = Completer<void>();
    _switchTail = completer.future;
    try {
      if (previous != null) {
        try {
          await previous;
        } on Object {
          // A failed previous switch still leaves the switch serialization free.
        }
      }
      final oldAccount = _activeAccountId;
      if (oldAccount == accountId) return;
      _switching = true;
      await _cancelAndPurge(oldAccount);
      _activeAccountId = accountId;
    } finally {
      _switching = false;
      if (!completer.isCompleted) completer.complete();
    }
  }

  /// Cancel active work and remove all files for the active account while
  /// keeping the same account active.
  Future<void> clear() async {
    final previous = _switchTail;
    final completer = Completer<void>();
    _switchTail = completer.future;
    try {
      if (previous != null) {
        try {
          await previous;
        } on Object {
          // Continue cleanup even if an earlier switch failed.
        }
      }
      await _cancelAndPurge(_activeAccountId);
    } finally {
      _switching = false;
      if (!completer.isCompleted) completer.complete();
    }
  }

  Future<void> _cancelAndPurge(String accountId) async {
    _switching = true;
    final runs = _runs.where((run) => run.accountId == accountId).toList();
    final futures = [for (final run in runs) _runFutures[run]];
    for (final run in runs) {
      run.cancel();
    }
    for (final future in futures) {
      if (future == null) continue;
      try {
        await future;
      } on Object {
        // Cancellation expected; cleanup still owns the staging files.
      }
    }
    final directory = Directory(
      '${root.path}${Platform.pathSeparator}$accountId',
    );
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  }

  Directory _refDirectory(_DownloadRun run) => Directory(
    '${root.path}${Platform.pathSeparator}${run.accountId}'
    '${Platform.pathSeparator}${run.refId}',
  );

  Future<File> _executeWithSlot(
    _DownloadRun run,
    void Function(int received, int total)? onProgress,
  ) async {
    try {
      await _acquireSlot(run);
    } on ContentDownloadException {
      if (run.hasSlot) _releaseSlot(run);
      if (run.cancelled) await _cleanupStaging(_refDirectory(run));
      rethrow;
    }
    try {
      return await _execute(run, onProgress);
    } finally {
      _releaseSlot(run);
    }
  }

  Future<void> _acquireSlot(_DownloadRun run) async {
    if (run.hasSlot) return;
    if (run.cancelled) throw _cancelledError;
    if (_activeTransfers < maxConcurrentTransfers) {
      run.hasSlot = true;
      _activeTransfers++;
      return;
    }
    final waiter = Completer<void>();
    run.slotWaiter = waiter;
    _slotWaiters.add(run);
    try {
      await waiter.future;
    } finally {
      run.slotWaiter = null;
    }
    if (run.cancelled) throw _cancelledError;
    if (!run.hasSlot) {
      throw StateError('download slot was not acquired');
    }
  }

  void _releaseSlot(_DownloadRun run) {
    if (run.hasSlot) {
      run.hasSlot = false;
      _activeTransfers--;
    }
    while (_slotWaiters.isNotEmpty &&
        _activeTransfers < maxConcurrentTransfers) {
      final waiter = _slotWaiters.removeAt(0);
      if (waiter.cancelled) {
        final pending = waiter.slotWaiter;
        if (pending != null && !pending.isCompleted) {
          pending.completeError(_cancelledError);
        }
        continue;
      }
      waiter.hasSlot = true;
      _activeTransfers++;
      final pending = waiter.slotWaiter;
      if (pending != null && !pending.isCompleted) pending.complete();
    }
  }

  Future<File> _execute(
    _DownloadRun run,
    void Function(int received, int total)? onProgress,
  ) async {
    final refDir = _refDirectory(run);
    if (run.cancelled) {
      await _cleanupStaging(refDir);
      throw const ContentDownloadException(
        ContentDownloadFailure.cancelled,
        'download cancelled',
      );
    }

    final ContentDownloadMetadata metadata;
    try {
      final transport = run.newTransport();
      metadata = await source.readMetadata(run.refId, cancellation: transport);
      run.clearTransport(transport);
    } on ContentDownloadException catch (error) {
      if (run.cancelled) {
        await _cleanupStaging(refDir);
        throw const ContentDownloadException(
          ContentDownloadFailure.cancelled,
          'download cancelled',
        );
      }
      if (error.failure == ContentDownloadFailure.network) rethrow;
      await _purgeRef(refDir);
      rethrow;
    } on Object {
      if (run.cancelled) {
        await _cleanupStaging(refDir);
        throw const ContentDownloadException(
          ContentDownloadFailure.cancelled,
          'download cancelled',
        );
      }
      throw const ContentDownloadException(
        ContentDownloadFailure.network,
        'host unavailable',
      );
    }
    if (run.cancelled) {
      await _cleanupStaging(refDir);
      throw const ContentDownloadException(
        ContentDownloadFailure.cancelled,
        'download cancelled',
      );
    }
    final target = File(
      '${refDir.path}${Platform.pathSeparator}v${metadata.version}-${metadata.sha256}',
    );
    final part = File('${target.path}.part');
    final state = File('${target.path}.state.json');
    final stateTemp = File('${target.path}.state.tmp');
    try {
      _validateMetadata(metadata, run.refId);
    } on ContentDownloadException {
      await _purgeRef(refDir);
      rethrow;
    }

    await _dropUnrelated(refDir, target, part, state, stateTemp);

    if (await target.exists()) {
      final matches = await _matches(target, metadata.size, metadata.sha256);
      if (run.cancelled) await _cancelWithCleanup(refDir);
      if (matches) {
        await _cleanupStaging(refDir);
        return target;
      }
      await _deleteIfExists(target);
    }

    var received = 0;
    final chunks = <_ChunkRecord>[];
    final trusted = await _loadVerifiedPrefix(
      part: part,
      state: state,
      stateTemp: stateTemp,
      metadata: metadata,
      chunks: chunks,
    );
    if (trusted != null) {
      received = trusted;
      onVerifyRetained?.call(received, metadata.size);
    } else {
      await _deleteIfExists(part);
      await _deleteIfExists(state);
      await _deleteIfExists(stateTemp);
    }
    if (run.cancelled) {
      await _cleanupStaging(refDir);
      throw const ContentDownloadException(
        ContentDownloadFailure.cancelled,
        'download cancelled',
      );
    }
    await refDir.create(recursive: true);
    if (trusted == null) {
      await _createEmpty(part);
      await _writeState(state, stateTemp, metadata, 0, chunks);
    }
    try {
      onProgress?.call(received, metadata.size);
    } on Object {
      // A progress observer cannot corrupt the download.
    }

    try {
      while (received < metadata.size) {
        if (run.cancelled) {
          await _cleanupStaging(refDir);
          throw const ContentDownloadException(
            ContentDownloadFailure.cancelled,
            'download cancelled',
          );
        }
        final length = min(metadata.chunkBytes, metadata.size - received);
        final offset = received;
        final ContentDownloadChunk chunk;
        final transport = run.newTransport();
        try {
          chunk = await source.readChunk(
            refId: run.refId,
            metadata: metadata,
            offset: offset,
            length: length,
            cancellation: transport,
          );
          run.clearTransport(transport);
        } on ContentDownloadException catch (error) {
          run.clearTransport(transport);
          if (run.cancelled) {
            await _cleanupStaging(refDir);
            throw const ContentDownloadException(
              ContentDownloadFailure.cancelled,
              'download cancelled',
            );
          }
          if (error.failure == ContentDownloadFailure.network) rethrow;
          await _purgeRef(refDir);
          rethrow;
        } on Object {
          run.clearTransport(transport);
          if (run.cancelled) {
            await _cleanupStaging(refDir);
            throw const ContentDownloadException(
              ContentDownloadFailure.cancelled,
              'download cancelled',
            );
          }
          throw const ContentDownloadException(
            ContentDownloadFailure.network,
            'download interrupted',
          );
        }
        if (run.cancelled) {
          await _cleanupStaging(refDir);
          throw const ContentDownloadException(
            ContentDownloadFailure.cancelled,
            'download cancelled',
          );
        }
        if (chunk.offset != offset ||
            chunk.length != length ||
            chunk.version != metadata.version ||
            chunk.sha256 != metadata.sha256 ||
            chunk.bytes.length != length) {
          await _purgeRef(refDir);
          throw const ContentDownloadException(
            ContentDownloadFailure.invalid,
            'content chunk metadata mismatch',
          );
        }
        final actualChunk = sha256.convert(chunk.bytes).toString();
        if (actualChunk != chunk.chunkSha256) {
          await _purgeRef(refDir);
          throw const ContentDownloadException(
            ContentDownloadFailure.digestMismatch,
            'content chunk digest mismatch',
          );
        }
        final handle = await part.open(mode: FileMode.append);
        try {
          await handle.setPosition(received);
          await handle.writeFrom(chunk.bytes);
          await handle.flush();
        } finally {
          await handle.close();
        }
        received += length;
        chunks.add(_ChunkRecord(offset, length, chunk.chunkSha256));
        await _writeState(state, stateTemp, metadata, received, chunks);
        try {
          onProgress?.call(received, metadata.size);
        } on Object {
          // A progress observer cannot corrupt committed download state.
        }
      }
      if (run.cancelled) {
        await _cleanupStaging(refDir);
        throw const ContentDownloadException(
          ContentDownloadFailure.cancelled,
          'download cancelled',
        );
      }
      if (await part.length() != metadata.size) {
        await _purgeRef(refDir);
        throw const ContentDownloadException(
          ContentDownloadFailure.invalid,
          'content size mismatch',
        );
      }
      final wholeDigest = (await sha256.bind(part.openRead()).single)
          .toString();
      if (run.cancelled) await _cancelWithCleanup(refDir);
      if (wholeDigest != metadata.sha256) {
        await _purgeRef(refDir);
        throw const ContentDownloadException(
          ContentDownloadFailure.digestMismatch,
          'content digest mismatch',
        );
      }
      if (await target.exists()) {
        final matches = await _matches(target, metadata.size, metadata.sha256);
        if (run.cancelled) await _cancelWithCleanup(refDir);
        if (matches) {
          await _cleanupStaging(refDir);
          return target;
        }
        await _deleteIfExists(target);
      }
      if (run.cancelled) await _cancelWithCleanup(refDir);
      await part.rename(target.path);
      await _deleteIfExists(state);
      await _deleteIfExists(stateTemp);
      return target;
    } on ContentDownloadException {
      rethrow;
    } on FileSystemException {
      throw const ContentDownloadException(
        ContentDownloadFailure.network,
        'local download storage failed',
      );
    }
  }

  void _validateMetadata(ContentDownloadMetadata metadata, String refId) {
    if (metadata.refId != refId ||
        metadata.version < 1 ||
        metadata.size < 0 ||
        metadata.chunkBytes < 1 ||
        metadata.chunkBytes > ContentDownloadLimits.maxChunkBytes ||
        !ContentDownloadLimits.sha256Pattern.hasMatch(metadata.sha256)) {
      throw const ContentDownloadException(
        ContentDownloadFailure.invalid,
        'invalid content metadata',
      );
    }
    if (metadata.size > ContentDownloadLimits.maxBytes) {
      throw const ContentDownloadException(
        ContentDownloadFailure.tooLarge,
        'content exceeds download limit',
      );
    }
  }

  /// Verify the ledger and every committed chunk. Returns the verified prefix
  /// length, truncating an uncommitted tail, or null when staging must restart.
  Future<int?> _loadVerifiedPrefix({
    required File part,
    required File state,
    required File stateTemp,
    required ContentDownloadMetadata metadata,
    required List<_ChunkRecord> chunks,
  }) async {
    chunks.clear();
    if (!await state.exists()) return null;
    Object? raw;
    try {
      raw = jsonDecode(await state.readAsString());
    } on Object {
      return null;
    }
    if (raw is! Map) return null;
    final version = raw['version'];
    final digest = raw['sha256'];
    final size = raw['size'];
    final received = raw['received'];
    final rawChunks = raw['chunks'];
    if (version != metadata.version ||
        digest != metadata.sha256 ||
        size != metadata.size ||
        received is! int ||
        received < 0 ||
        received > metadata.size ||
        rawChunks is! List) {
      return null;
    }
    var offset = 0;
    for (final item in rawChunks) {
      if (item is! Map) return null;
      final itemOffset = item['offset'];
      final itemLength = item['length'];
      final itemSha = item['sha256'];
      if (itemOffset != offset ||
          itemLength is! int ||
          itemLength < 1 ||
          itemLength > metadata.chunkBytes ||
          itemLength > metadata.size - offset ||
          itemSha is! String ||
          !ContentDownloadLimits.sha256Pattern.hasMatch(itemSha)) {
        return null;
      }
      chunks.add(_ChunkRecord(itemOffset as int, itemLength, itemSha));
      offset += itemLength;
    }
    if (offset != received) return null;
    if (!await part.exists()) return null;
    int partLength;
    try {
      partLength = await part.length();
    } on FileSystemException {
      return null;
    }
    if (partLength < received) return null;

    // Re-hash committed chunks in order. On the first mismatch only the valid
    // prefix survives; the rest of the ledger and file are discarded.
    var verified = 0;
    var validChunks = 0;
    final handle = await part.open(mode: FileMode.append);
    try {
      for (final record in chunks) {
        await handle.setPosition(record.offset);
        final bytes = await handle.read(record.length);
        if (bytes.length != record.length ||
            sha256.convert(bytes).toString() != record.sha256) {
          break;
        }
        verified += record.length;
        validChunks++;
      }
      await handle.truncate(verified);
      await handle.flush();
    } on FileSystemException {
      return null;
    } finally {
      await handle.close();
    }
    chunks.removeRange(validChunks, chunks.length);
    if (verified != received) {
      await _writeState(state, stateTemp, metadata, verified, chunks);
    }
    return verified;
  }

  Future<void> _createEmpty(File part) async {
    await part.parent.create(recursive: true);
    final handle = await part.open(mode: FileMode.write);
    try {
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  Future<void> _writeState(
    File state,
    File temp,
    ContentDownloadMetadata metadata,
    int received,
    List<_ChunkRecord> chunks,
  ) async {
    final payload = jsonEncode(<String, Object?>{
      'version': metadata.version,
      'sha256': metadata.sha256,
      'size': metadata.size,
      'received': received,
      'chunks': [for (final chunk in chunks) chunk.toJson()],
    });
    final handle = await temp.open(mode: FileMode.write);
    try {
      await handle.writeString(payload);
      await handle.flush();
    } finally {
      await handle.close();
    }
    // File.rename replaces an existing target atomically on supported
    // platforms, so a crash leaves either the old complete ledger or the new
    // one, never a missing ledger beside a long `.part`.
    await temp.rename(state.path);
  }

  Future<Never> _cancelWithCleanup(Directory refDir) async {
    await _cleanupStaging(refDir);
    throw _cancelledError;
  }

  Future<bool> _matches(File file, int size, String digest) async {
    try {
      if (await file.length() != size) return false;
      final actual = (await sha256.bind(file.openRead()).single).toString();
      return actual == digest;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _dropUnrelated(
    Directory refDir,
    File target,
    File part,
    File state,
    File stateTemp,
  ) async {
    if (!await refDir.exists()) return;
    final keep = {
      target.uri.pathSegments.last,
      part.uri.pathSegments.last,
      state.uri.pathSegments.last,
      stateTemp.uri.pathSegments.last,
    };
    await for (final entity in refDir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (!keep.contains(name)) {
        await _deleteIfExists(entity);
      }
    }
  }

  Future<void> _cleanupStaging(Directory refDir) async {
    if (!await refDir.exists()) return;
    await for (final entity in refDir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (name.endsWith('.part') ||
          name.endsWith('.state.json') ||
          name.endsWith('.state.tmp')) {
        await _deleteIfExists(entity);
      }
    }
    try {
      if (await refDir.list().isEmpty) await refDir.delete();
      final accountDir = refDir.parent;
      if (await accountDir.exists() && await accountDir.list().isEmpty) {
        await accountDir.delete();
      }
    } on FileSystemException {
      // Best-effort empty-directory cleanup; no file bytes remain either way.
    }
  }

  Future<void> _purgeRef(Directory refDir) async {
    try {
      if (await refDir.exists()) await refDir.delete(recursive: true);
    } on FileSystemException {
      // A later switch/cleanup retries; callers still receive the failure.
    }
  }

  Future<void> _deleteIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Best effort; the atomic rename/next resume rejects leftovers by hash.
    }
  }
}
