/// Installation sources, inspection and explicitly approved manager mutations.
///
/// This library is deliberately free of platform IO. A [PluginSourceReader]
/// supplies bounded package bytes; [PluginInstaller] always inspects those bytes
/// before it can install or update them.
library;

import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'plugin_compatibility.dart';
import 'plugin_ecosystem_common.dart';
import 'plugin_loader.dart';
import 'plugin_manager.dart';
import 'plugin_signature.dart';

enum PluginInstallationSourceKind {
  localPackage,
  remotePackage,
  localDirectory,
  git,
  tarball,
}

/// An immutable description of one package source.
///
/// Git commit identifiers, when supplied, must be full hexadecimal object IDs.
/// Tarballs always require an expected SHA-256. URI and path validation is done
/// by the IO boundary, where the platform and filesystem rules are available.
final class PluginInstallationSource {
  const PluginInstallationSource.localPackage(
    this.uri, {
    this.expectedSha256Hex,
  }) : kind = PluginInstallationSourceKind.localPackage,
       ref = null,
       expectedCommit = null,
       packagePath = null;

  const PluginInstallationSource.remotePackage(
    this.uri, {
    required this.expectedSha256Hex,
  }) : kind = PluginInstallationSourceKind.remotePackage,
       ref = null,
       expectedCommit = null,
       packagePath = null;

  const PluginInstallationSource.localDirectory(this.uri)
    : kind = PluginInstallationSourceKind.localDirectory,
      ref = null,
      expectedCommit = null,
      expectedSha256Hex = null,
      packagePath = null;

  const PluginInstallationSource.git(
    this.uri, {
    this.ref,
    this.expectedCommit,
    this.packagePath,
  }) : kind = PluginInstallationSourceKind.git,
       expectedSha256Hex = null;

  const PluginInstallationSource.tarball(
    this.uri, {
    required this.expectedSha256Hex,
  }) : kind = PluginInstallationSourceKind.tarball,
       ref = null,
       expectedCommit = null,
       packagePath = null;

  final PluginInstallationSourceKind kind;
  final Uri uri;
  final String? expectedSha256Hex;
  final String? ref;
  final String? expectedCommit;

  /// Optional safe relative directory containing `plugin.json` in a Git tree.
  final String? packagePath;
}

enum PluginInstallationIssueCode {
  invalidSource,
  sourceReadFailed,
  notFound,
  tooLarge,
  tooManyEntries,
  unsafePath,
  integrityMismatch,
  commitMismatch,
  httpFailure,
  redirectLimitExceeded,
  crossOriginRedirect,
  gitUnsupported,
  gitFailed,
  archiveInvalid,
  cancelled,
  approvalRequired,
  inspectionRequired,
  packageInvalid,
  installFailed,
  updateFailed,
  signatureInvalid,
}

final class PluginInstallationIssue {
  const PluginInstallationIssue(this.code, this.message, {this.path});

  final PluginInstallationIssueCode code;
  final String message;
  final String? path;

  @override
  String toString() =>
      path == null ? '${code.name}: $message' : '${code.name}($path): $message';
}

/// The bounded result returned by a platform source reader.
final class PluginSourceReadResult {
  const PluginSourceReadResult._({this.bytes, this.resolvedCommit, this.issue});

  factory PluginSourceReadResult.success(
    Uint8List bytes, {
    String? resolvedCommit,
  }) {
    return PluginSourceReadResult._(
      bytes: Uint8List.fromList(bytes),
      resolvedCommit: resolvedCommit,
    );
  }

  factory PluginSourceReadResult.failure(PluginInstallationIssue issue) {
    return PluginSourceReadResult._(issue: issue);
  }

  final Uint8List? bytes;
  final String? resolvedCommit;
  final PluginInstallationIssue? issue;

  bool get ok => bytes != null && issue == null;
}

/// Injectable boundary implemented by the platform IO adapter.
abstract interface class PluginSourceReader {
  Future<PluginSourceReadResult> read(
    PluginInstallationSource source, {
    PluginOperationCancellation? cancellation,
  });
}

enum PluginInstallationLogLevel { info, warning, error }

/// A structured, content-free installation log event.
final class PluginInstallationLogEntry {
  PluginInstallationLogEntry({
    required this.sequence,
    required this.timestamp,
    required this.operation,
    required this.stage,
    required this.level,
    required this.message,
    this.issueCode,
    Map<String, Object?> fields = const <String, Object?>{},
  }) : fields = Map<String, Object?>.unmodifiable(
         Map<String, Object?>.of(fields),
       );

  final int sequence;
  final DateTime timestamp;
  final String operation;
  final String stage;
  final PluginInstallationLogLevel level;
  final String message;
  final PluginInstallationIssueCode? issueCode;
  final Map<String, Object?> fields;
}

/// A read-only inspection summary. Only successful instances can be applied.
final class PluginInspection {
  const PluginInspection._({
    required this.ok,
    required this.source,
    this.bundle,
    this.permissions = const <String>{},
    this.sha256Hex,
    this.resolvedCommit,
    this.signature,
    this.loadIssues = const <PluginLoadIssue>[],
    this.issue,
    Map<String, Object?>? signatureEnvelope,
    Uint8List? bytes,
  }) : _bytes = bytes,
       _signatureEnvelope = signatureEnvelope;

  final bool ok;
  final PluginInstallationSource source;
  final PluginBundle? bundle;
  final Set<String> permissions;
  final String? sha256Hex;
  final String? resolvedCommit;
  final PluginSignatureVerificationResult? signature;
  final List<PluginLoadIssue> loadIssues;
  final PluginInstallationIssue? issue;
  final Uint8List? _bytes;
  final Map<String, Object?>? _signatureEnvelope;
}

final class PluginInstallationResult {
  const PluginInstallationResult._({
    required this.ok,
    this.bundleId,
    this.issue,
    this.managerOutcome,
  });

  final bool ok;
  final String? bundleId;
  final PluginInstallationIssue? issue;

  /// The original manager result, including its more specific rejection code.
  final PluginInstallOutcome? managerOutcome;
}

/// Inspects source bytes and applies them only after explicit user approval.
///
/// Cancellation is cooperative. It is checked before and after source IO and
/// immediately before manager mutation; cancelling after a manager mutation has
/// started does not roll that mutation back.
final class PluginInstaller {
  PluginInstaller({
    required PluginManager manager,
    required PluginSourceReader reader,
    required String platform,
    int hostApiVersion = pluginApiVersion,
    PluginPackageLimits packageLimits = const PluginPackageLimits(),
    String hostRuntimeVersion = jingyuPluginRuntimeVersion,
    Map<String, List<String>> compatibilityExemptions =
        const <String, List<String>>{},
    PluginInstallSource installSource = PluginInstallSource.imported,
    DateTime Function()? clock,
    void Function(PluginInstallationLogEntry entry)? onLog,
    PluginSignatureVerifier? signatureVerifier,
  }) : _manager = manager,
       _reader = reader,
       _platform = platform,
       _hostApiVersion = hostApiVersion,
       _packageLimits = packageLimits,
       _hostRuntimeVersion = hostRuntimeVersion,
       _compatibilityExemptions =
           Map<String, List<String>>.unmodifiable(<String, List<String>>{
             for (final entry in compatibilityExemptions.entries)
               entry.key: List<String>.unmodifiable(entry.value),
           }),
       _installSource = installSource,
       _clock = clock ?? DateTime.now,
       _onLog = onLog,
       _signatureVerifier =
           signatureVerifier ??
           PluginSignatureVerifier(
             trustStore: PluginSignatureTrustStore(
               trustedKeys: const <TrustedPublisherKey>[],
             ),
             policy: PluginSignaturePolicy.optional,
           );

  final PluginManager _manager;
  final PluginSourceReader _reader;
  final String _platform;
  final int _hostApiVersion;
  final PluginPackageLimits _packageLimits;
  final String _hostRuntimeVersion;
  final Map<String, List<String>> _compatibilityExemptions;
  final PluginInstallSource _installSource;
  final DateTime Function() _clock;
  final void Function(PluginInstallationLogEntry entry)? _onLog;
  final PluginSignatureVerifier _signatureVerifier;

  final List<PluginInstallationLogEntry> _logs = <PluginInstallationLogEntry>[];
  var _sequence = 0;

  List<PluginInstallationLogEntry> get logs =>
      List<PluginInstallationLogEntry>.unmodifiable(_logs);

  Future<PluginInspection> inspect(
    PluginInstallationSource source, {
    Object? signatureEnvelope,
    PluginOperationCancellation? cancellation,
  }) async {
    _log('inspect', 'read', 'Reading plugin source', source);
    final cancelled = _cancelledInspection(source, cancellation);
    if (cancelled != null) return cancelled;

    final PluginSourceReadResult read;
    try {
      read = await _reader.read(source, cancellation: cancellation);
    } catch (error) {
      return _failedInspection(
        source,
        PluginInstallationIssue(
          PluginInstallationIssueCode.sourceReadFailed,
          'Source read failed (${error.runtimeType})',
        ),
        stage: 'read',
      );
    }

    final cancelledAfterRead = _cancelledInspection(source, cancellation);
    if (cancelledAfterRead != null) return cancelledAfterRead;
    if (!read.ok) {
      return _failedInspection(
        source,
        read.issue ??
            const PluginInstallationIssue(
              PluginInstallationIssueCode.sourceReadFailed,
              'Source reader returned neither bytes nor a diagnostic',
            ),
        stage: 'read',
      );
    }

    final bytes = Uint8List.fromList(read.bytes!);
    if (source.kind == PluginInstallationSourceKind.git) {
      final commitIssue = _validateResolvedCommit(source, read.resolvedCommit);
      if (commitIssue != null) {
        return _failedInspection(source, commitIssue, stage: 'read');
      }
    }

    final loaded = loadPluginBundle(
      bytes,
      platform: _platform,
      hostApiVersion: _hostApiVersion,
      installedVersions: _manager.installedVersions,
      packageLimits: _packageLimits,
      expectedSha256Hex: source.expectedSha256Hex,
      hostRuntimeVersion: _hostRuntimeVersion,
      compatibilityExemptions: _compatibilityExemptions,
    );
    final issues = List<PluginLoadIssue>.unmodifiable(loaded.issues);
    if (!loaded.ok) {
      final issue = PluginInstallationIssue(
        PluginInstallationIssueCode.packageInvalid,
        issues.isEmpty
            ? 'Plugin package inspection failed'
            : issues.map((item) => item.toString()).join('; '),
        path: issues.isEmpty ? null : issues.first.path,
      );
      _log(
        'inspect',
        'inspect',
        'Plugin package inspection failed',
        source,
        level: PluginInstallationLogLevel.error,
        issueCode: issue.code,
      );
      return PluginInspection._(
        ok: false,
        source: source,
        sha256Hex: loaded.sha256Hex,
        resolvedCommit: read.resolvedCommit,
        loadIssues: issues,
        issue: issue,
      );
    }

    final inspected = loaded.bundle!;
    final permissions = Set<String>.unmodifiable(<String>{
      for (final entry in inspected.entries) ...entry.permissions,
    });
    final signature = await _signatureVerifier.verify(
      loadResult: loaded,
      retainedPackageBytes: bytes,
      envelope: signatureEnvelope,
      now: _clock(),
    );
    if (!signature.accepted) {
      const issue = PluginInstallationIssue(
        PluginInstallationIssueCode.signatureInvalid,
        'Plugin publisher signature verification failed',
      );
      _log(
        'inspect',
        'signature',
        'Plugin publisher signature verification failed',
        source,
        level: PluginInstallationLogLevel.error,
        issueCode: issue.code,
        fields: <String, Object?>{
          'status': signature.status.name,
          'sha256': inspected.sha256Hex,
          if (signature.keyId != null) 'keyId': signature.keyId,
        },
      );
      return PluginInspection._(
        ok: false,
        source: source,
        bundle: inspected.bundle,
        permissions: permissions,
        sha256Hex: inspected.sha256Hex,
        resolvedCommit: read.resolvedCommit,
        signature: signature,
        loadIssues: issues,
        issue: issue,
      );
    }
    _log(
      'inspect',
      'inspect',
      'Plugin package inspected',
      source,
      fields: <String, Object?>{
        'bundleId': inspected.bundle.id,
        'version': inspected.bundle.version.toString(),
        'sha256': inspected.sha256Hex,
        'signature': signature.status.name,
        if (signature.keyId != null) 'keyId': signature.keyId,
        if (read.resolvedCommit != null) 'commit': read.resolvedCommit,
      },
    );
    return PluginInspection._(
      ok: true,
      source: source,
      bundle: inspected.bundle,
      permissions: permissions,
      sha256Hex: inspected.sha256Hex,
      resolvedCommit: read.resolvedCommit,
      signature: signature,
      loadIssues: issues,
      signatureEnvelope: signatureEnvelope == null
          ? null
          : Map<String, Object?>.unmodifiable(
              Map<String, Object?>.from(
                (signatureEnvelope as Map).cast<String, Object?>(),
              ),
            ),
      bytes: bytes,
    );
  }

  Future<PluginInstallationResult> install(
    PluginInspection inspection, {
    bool userApproved = false,
    Set<String> grantedPermissions = const <String>{},
    PluginOperationCancellation? cancellation,
  }) {
    return _apply(
      inspection,
      update: false,
      userApproved: userApproved,
      grantedPermissions: grantedPermissions,
      cancellation: cancellation,
    );
  }

  Future<PluginInstallationResult> update(
    PluginInspection inspection, {
    bool userApproved = false,
    Set<String> grantedPermissions = const <String>{},
    PluginOperationCancellation? cancellation,
  }) {
    return _apply(
      inspection,
      update: true,
      userApproved: userApproved,
      grantedPermissions: grantedPermissions,
      cancellation: cancellation,
    );
  }

  Future<PluginInstallationResult> _apply(
    PluginInspection inspection, {
    required bool update,
    required bool userApproved,
    required Set<String> grantedPermissions,
    PluginOperationCancellation? cancellation,
  }) async {
    final operation = update ? 'update' : 'install';
    final source = inspection.source;
    _log(operation, 'approve', 'Waiting for explicit user approval', source);
    if (!inspection.ok || inspection._bytes == null) {
      return _applyFailure(
        operation,
        source,
        const PluginInstallationIssue(
          PluginInstallationIssueCode.inspectionRequired,
          'A successful source inspection is required',
        ),
      );
    }
    if (cancellation?.isCancelled ?? false) {
      return _applyFailure(operation, source, _cancelledIssue);
    }
    if (!userApproved) {
      return _applyFailure(
        operation,
        source,
        const PluginInstallationIssue(
          PluginInstallationIssueCode.approvalRequired,
          'Explicit user approval is required',
        ),
      );
    }
    if (_installSource != PluginInstallSource.imported &&
        _installSource != PluginInstallSource.market) {
      return _applyFailure(
        operation,
        source,
        const PluginInstallationIssue(
          PluginInstallationIssueCode.invalidSource,
          'Recorded install source must be imported or market',
        ),
      );
    }

    // A caller may deliberately inspect with one installer and apply with
    // another (for example imported -> market). Re-run the current installer's
    // signature policy against the retained bytes/envelope so that this
    // composition cannot bypass required signatures or a different trust set.
    try {
      final rechecked = loadPluginBundle(
        inspection._bytes,
        platform: _platform,
        hostApiVersion: _hostApiVersion,
        installedVersions: _manager.installedVersions,
        packageLimits: _packageLimits,
        expectedSha256Hex: source.expectedSha256Hex,
        hostRuntimeVersion: _hostRuntimeVersion,
        compatibilityExemptions: _compatibilityExemptions,
      );
      final signature = await _signatureVerifier.verify(
        loadResult: rechecked,
        retainedPackageBytes: inspection._bytes,
        envelope: inspection._signatureEnvelope,
        now: _clock(),
      );
      if (!signature.accepted) {
        return _applyFailure(
          operation,
          source,
          const PluginInstallationIssue(
            PluginInstallationIssueCode.signatureInvalid,
            'Plugin publisher signature verification failed',
          ),
        );
      }
    } on Object {
      return _applyFailure(
        operation,
        source,
        const PluginInstallationIssue(
          PluginInstallationIssueCode.signatureInvalid,
          'Plugin publisher signature verification failed',
        ),
      );
    }
    if (cancellation?.isCancelled ?? false) {
      return _applyFailure(operation, source, _cancelledIssue);
    }

    _log(operation, 'apply', 'Applying inspected package', source);
    final PluginInstallOutcome outcome;
    try {
      outcome = update
          ? await _manager.update(
              inspection._bytes,
              grantedPermissions: grantedPermissions,
              userApproved: true,
              expectedSha256Hex: inspection.sha256Hex,
            )
          : await _manager.install(
              inspection._bytes,
              source: _installSource,
              grantedPermissions: grantedPermissions,
              userApproved: true,
              expectedSha256Hex: inspection.sha256Hex,
            );
    } catch (error) {
      return _applyFailure(
        operation,
        source,
        PluginInstallationIssue(
          update
              ? PluginInstallationIssueCode.updateFailed
              : PluginInstallationIssueCode.installFailed,
          'Plugin manager threw unexpectedly (${error.runtimeType})',
        ),
      );
    }

    if (!outcome.ok) {
      return _applyFailure(
        operation,
        source,
        PluginInstallationIssue(
          update
              ? PluginInstallationIssueCode.updateFailed
              : PluginInstallationIssueCode.installFailed,
          outcome.issue?.toString() ?? 'Plugin manager rejected the package',
          path: outcome.issue?.path,
        ),
        managerOutcome: outcome,
      );
    }

    _log(
      operation,
      'complete',
      'Plugin package applied',
      source,
      fields: <String, Object?>{
        'bundleId': outcome.bundleId,
        'sha256': inspection.sha256Hex,
        if (inspection.resolvedCommit != null)
          'commit': inspection.resolvedCommit,
      },
    );
    return PluginInstallationResult._(
      ok: true,
      bundleId: outcome.bundleId,
      managerOutcome: outcome,
    );
  }

  PluginInspection? _cancelledInspection(
    PluginInstallationSource source,
    PluginOperationCancellation? cancellation,
  ) {
    if (!(cancellation?.isCancelled ?? false)) return null;
    return _failedInspection(source, _cancelledIssue, stage: 'read');
  }

  PluginInspection _failedInspection(
    PluginInstallationSource source,
    PluginInstallationIssue issue, {
    required String stage,
  }) {
    _log(
      'inspect',
      stage,
      issue.message,
      source,
      level: PluginInstallationLogLevel.error,
      issueCode: issue.code,
    );
    return PluginInspection._(ok: false, source: source, issue: issue);
  }

  PluginInstallationResult _applyFailure(
    String operation,
    PluginInstallationSource source,
    PluginInstallationIssue issue, {
    PluginInstallOutcome? managerOutcome,
  }) {
    _log(
      operation,
      'failed',
      issue.message,
      source,
      level: PluginInstallationLogLevel.error,
      issueCode: issue.code,
      fields: <String, Object?>{
        if (managerOutcome?.issue != null)
          'managerIssue': managerOutcome!.issue!.code.name,
      },
    );
    return PluginInstallationResult._(
      ok: false,
      issue: issue,
      managerOutcome: managerOutcome,
    );
  }

  void _log(
    String operation,
    String stage,
    String message,
    PluginInstallationSource source, {
    PluginInstallationLogLevel level = PluginInstallationLogLevel.info,
    PluginInstallationIssueCode? issueCode,
    Map<String, Object?> fields = const <String, Object?>{},
  }) {
    final entry = PluginInstallationLogEntry(
      sequence: ++_sequence,
      timestamp: _clock(),
      operation: operation,
      stage: stage,
      level: level,
      message: message,
      issueCode: issueCode,
      fields: <String, Object?>{'sourceKind': source.kind.name, ...fields},
    );
    _logs.add(entry);
    _onLog?.call(entry);
  }
}

const _cancelledIssue = PluginInstallationIssue(
  PluginInstallationIssueCode.cancelled,
  'Plugin operation was cancelled',
);

final RegExp _commitPattern = RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$');

PluginInstallationIssue? _validateResolvedCommit(
  PluginInstallationSource source,
  String? resolved,
) {
  final normalized = resolved?.trim().toLowerCase();
  if (normalized == null || !_commitPattern.hasMatch(normalized)) {
    return const PluginInstallationIssue(
      PluginInstallationIssueCode.gitFailed,
      'Git source did not resolve to a full commit ID',
    );
  }
  final expected = source.expectedCommit?.trim().toLowerCase();
  if (expected != null && expected != normalized) {
    return PluginInstallationIssue(
      PluginInstallationIssueCode.commitMismatch,
      'Resolved commit $normalized does not match expected $expected',
    );
  }
  return null;
}
