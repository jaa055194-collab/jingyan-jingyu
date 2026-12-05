/// dart:io adapters for bounded plugin source reads.
///
/// This entry point is intentionally separate from the pure Dart runtime. It
/// supports desktop/mobile filesystems and desktop Git processes. Android Git
/// sources fail explicitly because the platform has no supported Git process.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_net_guard/jingyu_net_guard.dart';

import 'src/plugin_ecosystem_common.dart';
import 'src/plugin_installation.dart';

export 'src/plugin_ecosystem_common.dart';
export 'src/plugin_installation.dart';

final class PluginIoLimits {
  const PluginIoLimits({
    this.maxPackageBytes = 64 * 1024 * 1024,
    this.maxEntries = 512,
    this.maxEntryBytes = 16 * 1024 * 1024,
    this.maxTotalEntryBytes = 64 * 1024 * 1024,
    this.maxProcessOutputBytes = 64 * 1024,
    this.maxRedirects = 3,
  });

  /// Maximum source/download bytes and maximum generated package bytes.
  final int maxPackageBytes;
  final int maxEntries;
  final int maxEntryBytes;
  final int maxTotalEntryBytes;
  final int maxProcessOutputBytes;
  final int maxRedirects;
}

final class PluginIoException implements Exception {
  const PluginIoException(this.issue);

  final PluginInstallationIssue issue;

  @override
  String toString() => issue.toString();
}

final class PluginProcessResult {
  const PluginProcessResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.stdoutBytes = const <int>[],
    this.stderrBytes = const <int>[],
  });

  final int exitCode;
  final String stdout;
  final String stderr;

  /// Undecoded stdout for binary process output such as Git archive tar.
  final List<int> stdoutBytes;
  final List<int> stderrBytes;
}

abstract interface class PluginProcessRunner {
  Future<PluginProcessResult> run(
    String executable,
    List<String> arguments, {
    Map<String, String> environment = const <String, String>{},
    int maxOutputBytes = 64 * 1024,
    PluginOperationCancellation? cancellation,
    bool includeParentEnvironment = false,
  });
}

/// Injectable low-level process start boundary, primarily for deterministic
/// lifecycle tests. The returned process must expose real stdout/stderr
/// semantics: exit does not imply stream done.
typedef PluginProcessFactory =
    Future<Process> Function(
      String executable,
      List<String> arguments, {
      Map<String, String>? environment,
      required bool includeParentEnvironment,
      required bool runInShell,
    });

/// A process runner with bounded combined stdout/stderr, cooperative
/// cancellation, a finite process timeout and SIGKILL escalation on POSIX.
/// Parent environment inheritance is opt-in only; diagnostics never include
/// captured output.
final class IoPluginProcessRunner implements PluginProcessRunner {
  const IoPluginProcessRunner({
    this.processTimeout = const Duration(seconds: 30),
    this.killGracePeriod = const Duration(seconds: 2),
    this.processFactory,
  });

  final Duration processTimeout;
  final Duration killGracePeriod;
  final PluginProcessFactory? processFactory;

  @override
  Future<PluginProcessResult> run(
    String executable,
    List<String> arguments, {
    Map<String, String> environment = const <String, String>{},
    int maxOutputBytes = 64 * 1024,
    PluginOperationCancellation? cancellation,
    bool includeParentEnvironment = false,
  }) async {
    _throwIfCancelled(cancellation);
    if (maxOutputBytes < 0) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.invalidSource,
          'Process output limit must be non-negative',
        ),
      );
    }

    final Process process;
    try {
      final factory = processFactory ?? Process.start;
      process = await factory(
        executable,
        arguments,
        environment: environment,
        includeParentEnvironment: includeParentEnvironment,
        runInShell: false,
      );
    } catch (error) {
      throw PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.gitFailed,
          'Unable to start Git process (${error.runtimeType})',
        ),
      );
    }

    final stdoutBytes = BytesBuilder(copy: false);
    final stderrBytes = BytesBuilder(copy: false);
    var exited = false;
    var killRequested = false;
    Object? failure;
    final failureSignal = Completer<void>();
    unawaited(
      process.exitCode.then<void>((_) {
        exited = true;
      }),
    );
    Timer? escalationTimer;
    void reportFailure(Object value) {
      if (failure != null) return;
      failure = value;
      if (!failureSignal.isCompleted) failureSignal.complete();
      if (killRequested) return;
      killRequested = true;
      process.kill();
      if (!Platform.isWindows) {
        escalationTimer = Timer(killGracePeriod, () {
          if (!exited) process.kill(ProcessSignal.sigkill);
        });
      }
    }

    void append(BytesBuilder target, List<int> chunk) {
      if (failure != null) return;
      if (stdoutBytes.length + stderrBytes.length + chunk.length >
          maxOutputBytes) {
        reportFailure(
          const PluginIoException(
            PluginInstallationIssue(
              PluginInstallationIssueCode.tooLarge,
              'Git process output exceeded its byte limit',
            ),
          ),
        );
        return;
      }
      target.add(chunk);
    }

    (Future<void>, StreamSubscription<List<int>>) collect(
      Stream<List<int>> stream,
      BytesBuilder target,
    ) {
      final done = Completer<void>();
      late final StreamSubscription<List<int>> subscription;
      subscription = stream.listen(
        (chunk) => append(target, chunk),
        onError: (Object error) {
          reportFailure(error);
          if (!done.isCompleted) done.complete();
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: false,
      );
      return (
        done.future.whenComplete(() => subscription.cancel()),
        subscription,
      );
    }

    final (stdoutDone, stdoutSubscription) = collect(
      process.stdout,
      stdoutBytes,
    );
    final (stderrDone, stderrSubscription) = collect(
      process.stderr,
      stderrBytes,
    );
    final cancellationTimer = Timer.periodic(const Duration(milliseconds: 20), (
      _,
    ) {
      if (cancellation?.isCancelled ?? false) {
        reportFailure(
          const PluginIoException(
            PluginInstallationIssue(
              PluginInstallationIssueCode.cancelled,
              'Plugin operation was cancelled',
            ),
          ),
        );
      }
    });
    final timeoutTimer = Timer(processTimeout, () {
      if (exited) return;
      reportFailure(
        const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.gitFailed,
            'Git process timed out',
          ),
        ),
      );
    });

    try {
      // A failure signal must win over a process that ignores termination.
      final first = await Future.any<Object?>([
        process.exitCode,
        failureSignal.future,
      ]);
      if (first is int) exited = true;
      // On Windows a killed parent can leave a grandchild holding inherited
      // stdout/stderr handles. A finite finalization grace period ensures this
      // operation can never hang on such handles; if they do not close, the
      // result is a diagnostic rather than partially trusted output.
      await Future.wait<void>(<Future<void>>[stdoutDone, stderrDone]).timeout(
        killGracePeriod,
        onTimeout: () {
          reportFailure(
            const PluginIoException(
              PluginInstallationIssue(
                PluginInstallationIssueCode.gitFailed,
                'Git process output finalization timed out',
              ),
            ),
          );
          unawaited(stdoutSubscription.cancel());
          unawaited(stderrSubscription.cancel());
          return <void>[];
        },
      );
      final pending = failure;
      if (pending is PluginIoException) throw pending;
      if (pending != null) {
        throw PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.gitFailed,
            'Git process output failed (${pending.runtimeType})',
          ),
        );
      }
      _throwIfCancelled(cancellation);
      final exitCode = first is int ? first : 0;
      final rawStdout = stdoutBytes.takeBytes();
      final rawStderr = stderrBytes.takeBytes();
      return PluginProcessResult(
        exitCode: exitCode,
        stdout: utf8.decode(rawStdout, allowMalformed: true),
        stderr: utf8.decode(rawStderr, allowMalformed: true),
        stdoutBytes: Uint8List.fromList(rawStdout),
        stderrBytes: Uint8List.fromList(rawStderr),
      );
    } finally {
      cancellationTimer.cancel();
      timeoutTimer.cancel();
      if (exited) {
        escalationTimer?.cancel();
      } else if (!killRequested) {
        process.kill();
      }
      // If a POSIX kill is still pending, deliberately leave escalationTimer
      // running so SIGKILL can fire after this operation has returned.
    }
  }
}

/// Bounded HTTP transport with SSRF validation, address pinning and manual,
/// same-origin redirect handling. Every redirect hop is validated and resolved
/// again before the next connection, so DNS rebinding cannot cross hops.
///
/// Automatic decompression is disabled so SHA-256 pins apply to the exact
/// downloaded representation. Each call owns and closes its [HttpClient].
final class IoPluginHttpTransport implements PluginHttpTransport {
  IoPluginHttpTransport({
    this.maxRedirects = 3,
    UrlChecker? checker,
    PinnedConnector connector = const SocketPinnedConnector(),
  }) : _checker = checker ?? UrlGuard().checkPinned,
       _connector = connector;

  final int maxRedirects;
  final UrlChecker _checker;
  final PinnedConnector _connector;

  Future<CheckedUrl> _check(String raw) async {
    final checked = await _checker(raw);
    final value = checked.valueOrNull;
    if (checked.isErr || value == null || value.addresses.isEmpty) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.invalidSource,
          'Remote URL failed network safety validation',
        ),
      );
    }
    return value;
  }

  @override
  Future<PluginHttpResponse> get(
    Uri uri, {
    required int maxBytes,
    PluginOperationCancellation? cancellation,
  }) async {
    if (maxBytes < 0 || maxRedirects < 0) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.invalidSource,
          'HTTP byte and redirect limits must be non-negative',
        ),
      );
    }
    _throwIfCancelled(cancellation);
    _validateHttpUri(uri);
    final initial = await _check(uri.toString());
    var current = initial.uri;
    var pinned = initial.addresses.first;
    _throwIfCancelled(cancellation);
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..autoUncompress = false;
    var redirects = 0;
    var clientClosed = false;
    ConnectionTask<Socket>? connection;
    void closeClient() {
      if (clientClosed) return;
      clientClosed = true;
      client.close(force: true);
    }

    client.connectionFactory = (target, proxyHost, proxyPort) async {
      if (clientClosed ||
          target.host.toLowerCase() != current.host.toLowerCase() ||
          target.port != current.port ||
          target.scheme != current.scheme ||
          proxyHost != null ||
          proxyPort != null) {
        throw const _PluginRequestRejected();
      }
      final task = await _connector.startConnect(
        pinned,
        current.port,
        secureHost: current.scheme == 'https' ? current.host : null,
      );
      connection = task;
      if (clientClosed) {
        task.cancel();
        unawaited(
          task.socket.then<void>(
            (socket) => socket.destroy(),
            onError: (Object _, StackTrace _) {},
          ),
        );
        throw const _PluginRequestRejected();
      }
      return task;
    };

    final cancellationWatcher = Timer.periodic(
      const Duration(milliseconds: 10),
      (_) {
        if (cancellation?.isCancelled ?? false) closeClient();
      },
    );

    try {
      while (true) {
        _throwIfCancelled(cancellation);
        final request = await client.openUrl('GET', current);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        final response = await request.close();
        _throwIfCancelled(cancellation);

        if (_isRedirect(response.statusCode)) {
          if (redirects >= maxRedirects) {
            throw const PluginIoException(
              PluginInstallationIssue(
                PluginInstallationIssueCode.redirectLimitExceeded,
                'HTTP redirect limit exceeded',
              ),
            );
          }
          final location = response.headers.value(HttpHeaders.locationHeader);
          if (location == null || location.isEmpty) {
            throw const PluginIoException(
              PluginInstallationIssue(
                PluginInstallationIssueCode.httpFailure,
                'HTTP redirect is missing a location',
              ),
            );
          }
          final Uri next;
          try {
            next = current.resolve(location);
          } on Object {
            throw const PluginIoException(
              PluginInstallationIssue(
                PluginInstallationIssueCode.httpFailure,
                'HTTP redirect location is invalid',
              ),
            );
          }
          _validateHttpUri(next);
          if (!_sameOrigin(current, next)) {
            throw const PluginIoException(
              PluginInstallationIssue(
                PluginInstallationIssueCode.crossOriginRedirect,
                'Cross-origin HTTP redirects are not allowed',
              ),
            );
          }
          if (next.userInfo.isNotEmpty || next.hasFragment) {
            throw const PluginIoException(
              PluginInstallationIssue(
                PluginInstallationIssueCode.invalidSource,
                'HTTP redirect target must not contain credentials or fragment',
              ),
            );
          }
          // Re-resolve and re-pin before every hop. The factory closure reads
          // these updated values, so a hostname that changes DNS after the
          // first response can never be connected.
          final nextChecked = await _check(next.toString());
          _throwIfCancelled(cancellation);
          redirects++;
          final subscription = response.listen(null);
          await subscription.cancel();
          current = nextChecked.uri;
          pinned = nextChecked.addresses.first;
          continue;
        }

        if (response.contentLength > maxBytes) {
          throw const PluginIoException(
            PluginInstallationIssue(
              PluginInstallationIssueCode.tooLarge,
              'HTTP response exceeds its byte limit',
            ),
          );
        }
        final bytes = await _readBounded(response, maxBytes, cancellation);
        _throwIfCancelled(cancellation);
        return PluginHttpResponse(
          statusCode: response.statusCode,
          bytes: bytes,
        );
      }
    } on PluginIoException {
      if (cancellation?.isCancelled ?? false) {
        _throwIfCancelled(cancellation);
      }
      rethrow;
    } catch (error) {
      if (cancellation?.isCancelled ?? false) {
        _throwIfCancelled(cancellation);
      }
      throw PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.httpFailure,
          'HTTP request failed (${error.runtimeType})',
        ),
      );
    } finally {
      clientClosed = true;
      cancellationWatcher.cancel();
      connection?.cancel();
      client.close(force: true);
    }
  }
}

final class _PluginRequestRejected implements Exception {
  const _PluginRequestRejected();
}

/// Filesystem, HTTP and Git implementation of [PluginSourceReader].
final class IoPluginSourceReader implements PluginSourceReader {
  IoPluginSourceReader({
    PluginHttpTransport? httpTransport,
    PluginProcessRunner? processRunner,
    this.limits = const PluginIoLimits(),
    String? platformName,
  }) : _httpTransport =
           httpTransport ??
           IoPluginHttpTransport(maxRedirects: limits.maxRedirects),
       _processRunner = processRunner ?? const IoPluginProcessRunner(),
       _platformName = platformName ?? Platform.operatingSystem;

  final PluginIoLimits limits;
  final PluginHttpTransport _httpTransport;
  final PluginProcessRunner _processRunner;
  final String _platformName;

  @override
  Future<PluginSourceReadResult> read(
    PluginInstallationSource source, {
    PluginOperationCancellation? cancellation,
  }) async {
    try {
      _validateLimits(limits);
      _throwIfCancelled(cancellation);
      return await switch (source.kind) {
        PluginInstallationSourceKind.localPackage => _readLocalPackage(
          source,
          cancellation,
        ),
        PluginInstallationSourceKind.remotePackage => _readRemotePackage(
          source,
          cancellation,
        ),
        PluginInstallationSourceKind.localDirectory => _readDirectory(
          source,
          cancellation,
        ),
        PluginInstallationSourceKind.tarball => _readTarball(
          source,
          cancellation,
        ),
        PluginInstallationSourceKind.git => _readGit(source, cancellation),
      };
    } on PluginIoException catch (error) {
      return PluginSourceReadResult.failure(error.issue);
    } catch (error) {
      return PluginSourceReadResult.failure(
        PluginInstallationIssue(
          PluginInstallationIssueCode.sourceReadFailed,
          'Source IO failed (${error.runtimeType})',
        ),
      );
    }
  }

  Future<PluginSourceReadResult> _readLocalPackage(
    PluginInstallationSource source,
    PluginOperationCancellation? cancellation,
  ) async {
    _validateFileUri(source.uri);
    final expected = _optionalDigest(source.expectedSha256Hex);
    final bytes = await _readFile(
      File.fromUri(source.uri),
      limits.maxPackageBytes,
      cancellation,
    );
    _verifyDigest(bytes, expected);
    return PluginSourceReadResult.success(bytes);
  }

  Future<PluginSourceReadResult> _readRemotePackage(
    PluginInstallationSource source,
    PluginOperationCancellation? cancellation,
  ) async {
    _validateDownloadUri(source.uri);
    final expected = _requiredDigest(source.expectedSha256Hex);
    final bytes = await _download(source.uri, cancellation);
    _verifyDigest(bytes, expected);
    return PluginSourceReadResult.success(bytes);
  }

  Future<PluginSourceReadResult> _readDirectory(
    PluginInstallationSource source,
    PluginOperationCancellation? cancellation,
  ) async {
    _validateFileUri(source.uri);
    final root = Directory.fromUri(source.uri);
    final rootType = await FileSystemEntity.type(root.path, followLinks: false);
    if (rootType == FileSystemEntityType.notFound) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.notFound,
          'Plugin directory does not exist',
        ),
      );
    }
    if (rootType != FileSystemEntityType.directory) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.unsafePath,
          'Plugin directory must be a real directory, not a link',
        ),
      );
    }

    final files = <String, Uint8List>{};
    final seen = <String>{};
    var total = 0;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      _throwIfCancelled(cancellation);
      final relative = _safeRelativePath(root, entity);
      if (entity is Link || relative == null) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.unsafePath,
            'Plugin directory contains an unsafe path or link',
          ),
        );
      }
      if (entity is Directory) continue;
      if (entity is! File) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.unsafePath,
            'Plugin directory contains a non-regular file',
          ),
        );
      }
      if (!seen.add(relative.toLowerCase())) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.unsafePath,
            'Plugin directory contains duplicate normalized paths',
          ),
        );
      }
      if (files.length >= limits.maxEntries) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.tooManyEntries,
            'Plugin directory exceeds its entry limit',
          ),
        );
      }
      final entityType = await FileSystemEntity.type(
        entity.path,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.file) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.unsafePath,
            'Plugin directory entry changed or is not a regular file',
          ),
        );
      }
      final stat = await FileStat.stat(entity.path);
      if (stat.size > limits.maxEntryBytes) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.tooLarge,
            'Plugin directory entry exceeds its byte limit',
          ),
        );
      }
      if (stat.size > limits.maxTotalEntryBytes - total) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.tooLarge,
            'Plugin directory exceeds its total entry byte limit',
          ),
        );
      }
      final remaining = limits.maxTotalEntryBytes - total;
      final cap = remaining < limits.maxEntryBytes
          ? remaining
          : limits.maxEntryBytes;
      final bytes = await _readFile(entity, cap, cancellation);
      total += bytes.length;
      files[relative] = bytes;
    }
    final bytes = _buildPackage(files, limits.maxPackageBytes);
    return PluginSourceReadResult.success(bytes);
  }

  Future<PluginSourceReadResult> _readTarball(
    PluginInstallationSource source,
    PluginOperationCancellation? cancellation,
  ) async {
    final expected = _requiredDigest(source.expectedSha256Hex);
    final Uint8List archive;
    if (source.uri.scheme == 'file') {
      _validateFileUri(source.uri);
      archive = await _readFile(
        File.fromUri(source.uri),
        limits.maxPackageBytes,
        cancellation,
      );
    } else {
      _validateDownloadUri(source.uri);
      archive = await _download(source.uri, cancellation);
    }
    _verifyDigest(archive, expected);
    _throwIfCancelled(cancellation);

    final tarBytes =
        archive.length >= 2 && archive[0] == 0x1F && archive[1] == 0x8B
        ? await _decodeGzip(archive, limits.maxPackageBytes, cancellation)
        : archive;
    final files = _decodeTar(tarBytes, limits, cancellation);
    final bytes = _buildPackage(
      _stripSingleRepositoryRoot(files),
      limits.maxPackageBytes,
    );
    return PluginSourceReadResult.success(bytes);
  }

  Future<PluginSourceReadResult> _readGit(
    PluginInstallationSource source,
    PluginOperationCancellation? cancellation,
  ) async {
    if (_platformName.toLowerCase() == 'android') {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.gitUnsupported,
          'Android does not support Git process installation sources',
        ),
      );
    }
    if (source.uri.scheme != 'file') {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.gitUnsupported,
          'Remote Git sources are unsupported; only local file Git is allowed',
        ),
      );
    }
    _validateGitUri(source.uri);
    final expected = source.expectedCommit?.trim().toLowerCase();
    if (expected != null && !_commitPattern.hasMatch(expected)) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.invalidSource,
          'Expected Git commit must be a full hexadecimal object ID',
        ),
      );
    }
    final ref = source.ref;
    if (ref != null &&
        (ref.isEmpty || ref.codeUnits.any((code) => code < 0x20))) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.invalidSource,
          'Git ref must be non-empty and contain no control characters',
        ),
      );
    }
    final packagePath = source.packagePath == null
        ? null
        : sanitizePackageEntryPath(source.packagePath!);
    if (source.packagePath != null && packagePath == null) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.unsafePath,
          'Git package path must be a safe relative directory',
        ),
      );
    }

    final temp = await Directory.systemTemp.createTemp('jingyu_plugin_git_');
    try {
      // Shallow clone reads the local repository HEAD only. An explicit ref or a
      // fixed expected commit is fetched into FETCH_HEAD; otherwise HEAD is used.
      // A failed fetch is a clear Git failure; we never inspect unrelated HEAD.
      final revision = ref ?? expected ?? 'HEAD';
      final checkout = '${temp.path}${Platform.pathSeparator}repository';
      await _runGit(<String>[
        'clone',
        '--depth=1',
        '--single-branch',
        '--filter=blob:none',
        '--no-checkout',
        '--no-hardlinks',
        '--quiet',
        '--',
        source.uri.toString(),
        checkout,
      ], cancellation);
      _throwIfCancelled(cancellation);

      if (ref != null || expected != null) {
        await _runGit(<String>[
          '-C',
          checkout,
          'fetch',
          '--depth=1',
          '--filter=blob:none',
          '--quiet',
          '--',
          'origin',
          revision,
        ], cancellation);
        _throwIfCancelled(cancellation);
      }

      final resolveTarget = ref == null && expected == null
          ? 'HEAD'
          : 'FETCH_HEAD';
      final resolvedResult = await _runGit(<String>[
        '-C',
        checkout,
        'rev-parse',
        '--verify',
        '--end-of-options',
        '$resolveTarget^{commit}',
      ], cancellation);
      final resolved = resolvedResult.stdout.trim().toLowerCase();
      if (!_commitPattern.hasMatch(resolved)) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.gitFailed,
            'Git did not resolve a full commit ID',
          ),
        );
      }
      if (expected != null && resolved != expected) {
        throw PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.commitMismatch,
            'Resolved commit $resolved does not match expected $expected',
          ),
        );
      }
      _throwIfCancelled(cancellation);

      final tree = packagePath == null ? resolved : '$resolved:$packagePath';
      final archiveResult = await _runGit(
        <String>['-C', checkout, 'archive', '--format=tar', tree],
        cancellation,
        maxOutputBytes: limits.maxPackageBytes,
      );
      _throwIfCancelled(cancellation);
      final rawArchive = archiveResult.stdoutBytes;
      if (rawArchive.length > limits.maxPackageBytes) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.tooLarge,
            'Git archive stdout exceeded its byte limit',
          ),
        );
      }
      final archive = Uint8List.fromList(rawArchive);
      final files = _decodeTar(archive, limits, cancellation);
      final bytes = _buildPackage(files, limits.maxPackageBytes);
      return PluginSourceReadResult.success(bytes, resolvedCommit: resolved);
    } finally {
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    }
  }

  Future<PluginProcessResult> _runGit(
    List<String> arguments,
    PluginOperationCancellation? cancellation, {
    int? maxOutputBytes,
  }) async {
    _throwIfCancelled(cancellation);
    final result = await _processRunner.run(
      'git',
      <String>['-c', 'credential.helper=', ...arguments],
      environment: _gitEnvironment(),
      maxOutputBytes: maxOutputBytes ?? limits.maxProcessOutputBytes,
      cancellation: cancellation,
      includeParentEnvironment: false,
    );
    _throwIfCancelled(cancellation);
    if (result.exitCode != 0) {
      throw PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.gitFailed,
          'Git process failed with exit code ${result.exitCode}',
        ),
      );
    }
    return result;
  }

  Future<Uint8List> _download(
    Uri uri,
    PluginOperationCancellation? cancellation,
  ) async {
    final response = await _httpTransport.get(
      uri,
      maxBytes: limits.maxPackageBytes,
      cancellation: cancellation,
    );
    _throwIfCancelled(cancellation);
    if (response.statusCode != HttpStatus.ok) {
      throw PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.httpFailure,
          'HTTP source returned status ${response.statusCode}',
        ),
      );
    }
    if (response.bytes.length > limits.maxPackageBytes) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.tooLarge,
          'HTTP transport returned more bytes than requested',
        ),
      );
    }
    return Uint8List.fromList(response.bytes);
  }
}

Map<String, String> _gitEnvironment() {
  // Copy only a minimal execution-path allowlist. Crucially, GIT_ASKPASS,
  // SSH_ASKPASS and GIT_CONFIG_* cannot leak in from the parent environment.
  final environment = <String, String>{
    'PATH': Platform.environment['PATH'] ?? '',
    'GIT_TERMINAL_PROMPT': '0',
    'GCM_INTERACTIVE': 'Never',
    // Empty credential helper explicitly disables implicit host helpers.
    'GIT_CONFIG_NOSYSTEM': '1',
    'GIT_CONFIG_GLOBAL': Platform.isWindows ? 'NUL' : '/dev/null',
    'SSH_ASKPASS_REQUIRE': 'never',
    'GIT_SSH_COMMAND': 'ssh -oBatchMode=yes',
  };
  if (Platform.isWindows) {
    for (final name in <String>[
      'SystemRoot',
      'SystemDrive',
      'TEMP',
      'TMP',
      'COMSPEC',
      'PATHEXT',
    ]) {
      final value = Platform.environment[name];
      if (value != null) environment[name] = value;
    }
  }
  return environment;
}

final _digestPattern = RegExp(r'^[0-9a-f]{64}$');
final _commitPattern = RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$');

void _validateLimits(PluginIoLimits limits) {
  if (limits.maxPackageBytes <= 0 ||
      limits.maxEntries <= 0 ||
      limits.maxEntryBytes <= 0 ||
      limits.maxTotalEntryBytes <= 0 ||
      limits.maxProcessOutputBytes < 0 ||
      limits.maxRedirects < 0) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.invalidSource,
        'Plugin IO limits are invalid',
      ),
    );
  }
}

void _validateFileUri(Uri uri) {
  if (uri.scheme != 'file' ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.invalidSource,
        'Local source must be a plain file URI',
      ),
    );
  }
}

void _validateDownloadUri(Uri uri) {
  _validateHttpUri(uri);
  if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.invalidSource,
        'Remote source must not contain credentials, query or fragment',
      ),
    );
  }
}

void _validateHttpUri(Uri uri) {
  if ((uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.invalidSource,
        'HTTP source must be an absolute http(s) URI',
      ),
    );
  }
}

void _validateGitUri(Uri uri) {
  if (uri.scheme != 'file' || uri.hasQuery || uri.hasFragment) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.invalidSource,
        'Git source must be a local file URI without query/fragment',
      ),
    );
  }
  if (uri.userInfo.isNotEmpty) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.invalidSource,
        'Git source must not contain embedded credentials',
      ),
    );
  }
}

String _requiredDigest(String? value) {
  final normalized = value?.trim().toLowerCase();
  if (normalized == null || !_digestPattern.hasMatch(normalized)) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.invalidSource,
        'A full SHA-256 digest is required',
      ),
    );
  }
  return normalized;
}

String? _optionalDigest(String? value) {
  if (value == null) return null;
  return _requiredDigest(value);
}

void _verifyDigest(Uint8List bytes, String? expected) {
  if (expected == null) return;
  final actual = crypto.sha256.convert(bytes).toString();
  if (actual != expected) {
    throw PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.integrityMismatch,
        'Source SHA-256 mismatch: actual $actual, expected $expected',
      ),
    );
  }
}

Future<Uint8List> _readFile(
  File file,
  int maxBytes,
  PluginOperationCancellation? cancellation,
) async {
  _throwIfCancelled(cancellation);
  final fileType = await FileSystemEntity.type(file.path, followLinks: false);
  if (fileType == FileSystemEntityType.notFound) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.notFound,
        'Plugin source file does not exist',
      ),
    );
  }
  if (fileType != FileSystemEntityType.file) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.unsafePath,
        'Plugin source must be a regular file, not a link',
      ),
    );
  }
  final stat = await FileStat.stat(file.path);
  if (stat.size > maxBytes) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.tooLarge,
        'Plugin source file exceeds its byte limit',
      ),
    );
  }
  final bytes = await _readBounded(file.openRead(), maxBytes, cancellation);
  _throwIfCancelled(cancellation);
  return bytes;
}

Future<Uint8List> _readBounded(
  Stream<List<int>> stream,
  int maxBytes,
  PluginOperationCancellation? cancellation,
) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    _throwIfCancelled(cancellation);
    if (chunk.length > maxBytes - builder.length) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.tooLarge,
          'Source stream exceeds its byte limit',
        ),
      );
    }
    builder.add(chunk);
  }
  return Uint8List.fromList(builder.takeBytes());
}

Future<Uint8List> _decodeGzip(
  Uint8List bytes,
  int maxBytes,
  PluginOperationCancellation? cancellation,
) {
  const chunkSize = 16 * 1024;
  final input = Stream<List<int>>.fromIterable(<List<int>>[
    for (var offset = 0; offset < bytes.length; offset += chunkSize)
      bytes.sublist(
        offset,
        offset + chunkSize > bytes.length ? bytes.length : offset + chunkSize,
      ),
  ]);
  return _readBounded(input.transform(gzip.decoder), maxBytes, cancellation);
}

String? _safeRelativePath(Directory root, FileSystemEntity entity) {
  final rootSegments = root.absolute.uri.pathSegments.toList();
  final entitySegments = entity.absolute.uri.pathSegments.toList();
  // Directory URIs end in '/', while file URIs do not. The trailing empty
  // segment is a URI marker, not a path component.
  if (rootSegments.isNotEmpty && rootSegments.last.isEmpty) {
    rootSegments.removeLast();
  }
  if (entitySegments.isNotEmpty && entitySegments.last.isEmpty) {
    entitySegments.removeLast();
  }
  if (entitySegments.length <= rootSegments.length) return null;
  final caseInsensitive = Platform.isWindows;
  for (var index = 0; index < rootSegments.length; index++) {
    var left = rootSegments[index];
    var right = entitySegments[index];
    if (caseInsensitive) {
      left = left.toLowerCase();
      right = right.toLowerCase();
    }
    if (left != right) return null;
  }
  final relative = entitySegments.sublist(rootSegments.length).join('/');
  return sanitizePackageEntryPath(relative);
}

Uint8List _buildPackage(Map<String, Uint8List> files, int maxPackageBytes) {
  final manifestBytes = files['plugin.json'];
  if (manifestBytes == null) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.archiveInvalid,
        'Source must contain plugin.json at its package root',
        path: 'plugin.json',
      ),
    );
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(manifestBytes));
  } on Object {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.archiveInvalid,
        'Source plugin.json is not valid UTF-8 JSON',
        path: 'plugin.json',
      ),
    );
  }
  if (decoded is! Map) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.archiveInvalid,
        'Source plugin.json must be a JSON object',
        path: 'plugin.json',
      ),
    );
  }
  final manifest = <String, Object?>{};
  for (final entry in decoded.entries) {
    final key = entry.key;
    if (key is! String) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.archiveInvalid,
          'Source plugin.json keys must be strings',
          path: 'plugin.json',
        ),
      );
    }
    manifest[key] = entry.value;
  }
  final additional = <String, List<int>>{
    for (final entry in files.entries)
      if (entry.key != 'plugin.json') entry.key: entry.value,
  };
  final BuiltPluginPackage built;
  try {
    built = buildPluginPackage(manifest: manifest, files: additional);
  } on PluginPackageBuildException {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.archiveInvalid,
        'Source files cannot form a valid plugin package',
      ),
    );
  }
  if (built.bytes.length > maxPackageBytes) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.tooLarge,
        'Generated plugin package exceeds its byte limit',
      ),
    );
  }
  return built.bytes;
}

Map<String, Uint8List> _stripSingleRepositoryRoot(
  Map<String, Uint8List> files,
) {
  if (files.containsKey('plugin.json') || files.isEmpty) return files;
  String? root;
  for (final path in files.keys) {
    final separator = path.indexOf('/');
    if (separator <= 0) return files;
    final current = path.substring(0, separator);
    if (root != null && root != current) return files;
    root = current;
  }
  if (root == null || !files.containsKey('$root/plugin.json')) return files;
  return <String, Uint8List>{
    for (final entry in files.entries)
      entry.key.substring(root.length + 1): entry.value,
  };
}

Map<String, Uint8List> _decodeTar(
  Uint8List bytes,
  PluginIoLimits limits,
  PluginOperationCancellation? cancellation,
) {
  final files = <String, Uint8List>{};
  final seen = <String>{};
  var offset = 0;
  var entries = 0;
  var total = 0;
  String? paxPath;
  String? longName;

  while (offset + 512 <= bytes.length) {
    _throwIfCancelled(cancellation);
    final header = Uint8List.sublistView(bytes, offset, offset + 512);
    if (header.every((byte) => byte == 0)) break;
    entries++;
    if (entries > limits.maxEntries) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.tooManyEntries,
          'Tar archive exceeds its entry limit',
        ),
      );
    }
    _verifyTarChecksum(header);
    final size = _tarOctal(header, 124, 12);
    if (size < 0 || size > limits.maxEntryBytes) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.tooLarge,
          'Tar entry exceeds its byte limit',
        ),
      );
    }
    final dataStart = offset + 512;
    if (size > bytes.length - dataStart) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.archiveInvalid,
          'Tar entry extends beyond the archive',
        ),
      );
    }
    final dataEnd = dataStart + size;
    final type = _tarString(header, 156, 1);
    final headerName = _tarHeaderName(header);
    final data = dataStart == dataEnd
        ? Uint8List(0)
        : Uint8List.sublistView(bytes, dataStart, dataEnd);

    if (type == 'x' || type == 'g') {
      final records = _parsePax(data);
      paxPath = type == 'x' ? records['path'] : null;
      offset = dataStart + ((size + 511) ~/ 512) * 512;
      continue;
    }
    if (type == 'L') {
      longName = utf8.decode(data).split('\x00').first.trimRight();
      offset = dataStart + ((size + 511) ~/ 512) * 512;
      continue;
    }
    if (type == '1' || type == '2') {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.unsafePath,
          'Tar links are not allowed',
        ),
      );
    }

    final name = paxPath ?? longName ?? headerName;
    paxPath = null;
    longName = null;
    final safe = sanitizePackageEntryPath(name);
    if (safe == null) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.unsafePath,
          'Tar archive contains an unsafe entry path',
        ),
      );
    }
    if (!seen.add(safe.toLowerCase())) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.unsafePath,
          'Tar archive contains duplicate normalized paths',
        ),
      );
    }

    if (type == '' || type == '0') {
      if (size > limits.maxTotalEntryBytes - total) {
        throw const PluginIoException(
          PluginInstallationIssue(
            PluginInstallationIssueCode.tooLarge,
            'Tar archive exceeds its total entry byte limit',
          ),
        );
      }
      total += size;
      files[safe] = Uint8List.fromList(data);
    } else if (type != '5') {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.archiveInvalid,
          'Tar archive contains an unsupported entry type',
        ),
      );
    }
    offset = dataStart + ((size + 511) ~/ 512) * 512;
  }
  return files;
}

void _verifyTarChecksum(Uint8List header) {
  final expected = _tarOctal(header, 148, 8);
  var actual = 0;
  for (var index = 0; index < header.length; index++) {
    actual += index >= 148 && index < 156 ? 32 : header[index];
  }
  if (actual != expected) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.archiveInvalid,
        'Tar header checksum is invalid',
      ),
    );
  }
}

String _tarHeaderName(Uint8List header) {
  final name = _tarString(header, 0, 100);
  final prefix = _tarString(header, 345, 155);
  return prefix.isEmpty ? name : '$prefix/$name';
}

String _tarString(Uint8List bytes, int offset, int length) {
  var end = offset;
  final limit = offset + length;
  while (end < limit && bytes[end] != 0) {
    end++;
  }
  try {
    return utf8.decode(bytes.sublist(offset, end));
  } on FormatException {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.archiveInvalid,
        'Tar header contains invalid UTF-8',
      ),
    );
  }
}

int _tarOctal(Uint8List bytes, int offset, int length) {
  final text = _tarString(bytes, offset, length).trim();
  if (text.isEmpty) return 0;
  var value = 0;
  for (final code in text.codeUnits) {
    if (code < 0x30 || code > 0x37) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.archiveInvalid,
          'Tar numeric header is not valid octal',
        ),
      );
    }
    value = value * 8 + code - 0x30;
  }
  return value;
}

Map<String, String> _parsePax(Uint8List bytes) {
  final records = <String, String>{};
  var offset = 0;
  while (offset < bytes.length) {
    var space = offset;
    while (space < bytes.length && bytes[space] != 0x20) {
      space++;
    }
    if (space == offset || space >= bytes.length) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.archiveInvalid,
          'Tar PAX record is malformed',
        ),
      );
    }
    final length = int.tryParse(utf8.decode(bytes.sublist(offset, space)));
    if (length == null || length <= 0 || length > bytes.length - offset) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.archiveInvalid,
          'Tar PAX record length is invalid',
        ),
      );
    }
    final end = offset + length;
    final record = utf8.decode(bytes.sublist(space + 1, end));
    final equals = record.indexOf('=');
    if (equals <= 0) {
      throw const PluginIoException(
        PluginInstallationIssue(
          PluginInstallationIssueCode.archiveInvalid,
          'Tar PAX record has no key/value',
        ),
      );
    }
    records[record.substring(0, equals)] = record
        .substring(equals + 1)
        .replaceFirst(RegExp(r'\n$'), '');
    offset = end;
  }
  return records;
}

bool _isRedirect(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;

bool _sameOrigin(Uri left, Uri right) =>
    left.scheme == right.scheme &&
    left.host.toLowerCase() == right.host.toLowerCase() &&
    left.port == right.port;

void _throwIfCancelled(PluginOperationCancellation? cancellation) {
  if (cancellation?.isCancelled ?? false) {
    throw const PluginIoException(
      PluginInstallationIssue(
        PluginInstallationIssueCode.cancelled,
        'Plugin operation was cancelled',
      ),
    );
  }
}
