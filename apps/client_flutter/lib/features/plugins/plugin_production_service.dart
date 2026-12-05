// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem_io.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';

import '../../data/plugin_state_store.dart';

final class _MemorySourceReader implements PluginSourceReader {
  _MemorySourceReader(this.bytes);
  final Uint8List bytes;

  @override
  Future<PluginSourceReadResult> read(
    PluginInstallationSource source, {
    PluginOperationCancellation? cancellation,
  }) async => PluginSourceReadResult.success(bytes);
}

final class _CapturingSourceReader implements PluginSourceReader {
  _CapturingSourceReader(this.delegate);
  final PluginSourceReader delegate;
  Uint8List? bytes;

  @override
  Future<PluginSourceReadResult> read(
    PluginInstallationSource source, {
    PluginOperationCancellation? cancellation,
  }) async {
    final result = await delegate.read(source, cancellation: cancellation);
    if (result.ok) bytes = Uint8List.fromList(result.bytes!);
    return result;
  }
}

final class PluginApplyResult {
  const PluginApplyResult({
    required this.ok,
    this.bundleId,
    this.issue,
    this.managerOutcome,
    this.packageWriteFailed = false,
  });

  final bool ok;
  final String? bundleId;
  final PluginInstallationIssue? issue;
  final PluginInstallOutcome? managerOutcome;
  final bool packageWriteFailed;
}

final class PluginPreparedInstallation {
  PluginPreparedInstallation._({
    required this._installer,
    required this.inspection,
    required this._bytes,
    required this._packageFiles,
    required this._update,
    this._cancellation,
    this.issue,
  });

  final PluginInstaller _installer;
  final PluginInspection inspection;
  final Uint8List _bytes;
  final PluginPackageStore? _packageFiles;
  final bool _update;
  final PluginOperationCancellation? _cancellation;
  final PluginInstallationIssue? issue;

  bool get ok =>
      issue == null && inspection.ok && !(_cancellation?.isCancelled ?? false);
  int get sizeBytes => _bytes.length;

  Future<PluginApplyResult> apply({
    bool userApproved = false,
    Set<String>? grantedPermissions,
  }) async {
    if (!userApproved) {
      return const PluginApplyResult(
        ok: false,
        issue: PluginInstallationIssue(
          PluginInstallationIssueCode.approvalRequired,
          'Explicit user approval is required',
        ),
      );
    }
    if (_cancellation?.isCancelled ?? false) {
      return const PluginApplyResult(
        ok: false,
        issue: PluginInstallationIssue(
          PluginInstallationIssueCode.cancelled,
          'Remote inspection was cancelled by disabling or reconfiguration',
        ),
      );
    }
    if (!ok) {
      return PluginApplyResult(
        ok: false,
        issue:
            issue ??
            inspection.issue ??
            const PluginInstallationIssue(
              PluginInstallationIssueCode.inspectionRequired,
              'A successful inspection is required',
            ),
      );
    }
    if (crypto.sha256.convert(_bytes).toString() != inspection.sha256Hex) {
      return const PluginApplyResult(
        ok: false,
        issue: PluginInstallationIssue(
          PluginInstallationIssueCode.integrityMismatch,
          'Inspected bytes changed before approval',
        ),
      );
    }
    final result = _update
        ? await _installer.update(
            inspection,
            userApproved: true,
            grantedPermissions: grantedPermissions ?? inspection.permissions,
            cancellation: _cancellation,
          )
        : await _installer.install(
            inspection,
            userApproved: true,
            grantedPermissions: grantedPermissions ?? inspection.permissions,
            cancellation: _cancellation,
          );
    var writeFailed = false;
    if (result.ok && _packageFiles != null) {
      final installed = _packageFiles;
      try {
        await installed.writePackage(inspection.sha256Hex!, _bytes);
      } catch (_) {
        // The manager has committed; do not misreport it as rolled back.
        writeFailed = true;
      }
    }
    return PluginApplyResult(
      ok: result.ok,
      bundleId: result.bundleId,
      issue: result.issue,
      managerOutcome: result.managerOutcome,
      packageWriteFailed: writeFailed,
    );
  }
}

/// Production composition for inspected installs and explicitly enabled indexes.
/// The service never creates a trusted key from remote metadata.
final class PluginProductionService {
  PluginProductionService({
    required this.manager,
    required this.platform,
    this.packageFiles,
    PluginSourceReader? sourceReader,
    PluginHttpTransport? httpTransport,
    PluginSignatureVerifier? signatureVerifier,
  }) : _sourceReader = sourceReader,
       _httpTransport = httpTransport,
       _localVerifier = signatureVerifier,
       _remoteVerifier = signatureVerifier;

  final PluginManager manager;
  final String platform;
  final PluginPackageStore? packageFiles;
  final PluginSourceReader? _sourceReader;
  final PluginHttpTransport? _httpTransport;
  PluginHttpTransport? _guardedHttpTransport;
  PluginSignatureVerifier? _localVerifier;
  PluginSignatureVerifier? _remoteVerifier;
  PluginMarketIndex? _index;
  PluginOperationCancellation? _remoteCancellation;
  var _remoteGeneration = 0;
  var _remoteEnabled = false;

  bool get remoteEnabled => _remoteEnabled;
  Uri? get remoteIndexUri => _remoteUri;
  Uri? _remoteUri;
  PluginSignatureVerifier get signatureVerifier => _remoteOrDefault;

  /// One guarded transport for both remote index reads and package downloads.
  PluginHttpTransport get _transport =>
      _httpTransport ?? (_guardedHttpTransport ??= IoPluginHttpTransport());

  set signatureVerifier(PluginSignatureVerifier value) {
    _localVerifier = value;
    _remoteVerifier = value;
  }

  /// W-7: remote market packages require a trusted signature by default; local
  /// imports keep the explicit, visible unsigned downgrade path unless the user
  /// opts into the stricter local policy.
  void configureTrust({
    required Iterable<TrustedPublisherKey> trustedKeys,
    Set<String> revokedKeyIds = const <String>{},
    bool requireSignatures = true,
    bool requireLocalSignatures = false,
  }) {
    final trustStore = PluginSignatureTrustStore(
      trustedKeys: trustedKeys,
      revokedKeyIds: revokedKeyIds,
    );
    _localVerifier = PluginSignatureVerifier(
      trustStore: trustStore,
      policy: requireLocalSignatures
          ? PluginSignaturePolicy.required
          : PluginSignaturePolicy.optional,
    );
    _remoteVerifier = PluginSignatureVerifier(
      trustStore: trustStore,
      policy: requireSignatures
          ? PluginSignaturePolicy.required
          : PluginSignaturePolicy.optional,
    );
  }

  PluginSignatureVerifier get _localOrDefault =>
      _localVerifier ??
      PluginSignatureVerifier(
        trustStore: PluginSignatureTrustStore(trustedKeys: const []),
        policy: PluginSignaturePolicy.optional,
      );

  PluginSignatureVerifier get _remoteOrDefault =>
      _remoteVerifier ??
      PluginSignatureVerifier(
        trustStore: PluginSignatureTrustStore(trustedKeys: const []),
        policy: PluginSignaturePolicy.required,
      );

  PluginSignatureVerifier _verifierFor(PluginInstallSource source) =>
      source == PluginInstallSource.market
      ? _remoteOrDefault
      : _localOrDefault;

  PluginInstaller _installer(
    PluginSourceReader reader,
    PluginInstallSource source,
  ) => PluginInstaller(
    manager: manager,
    reader: reader,
    platform: platform,
    installSource: source,
    signatureVerifier: _verifierFor(source),
  );

  Future<PluginPreparedInstallation> inspectLocal(
    Uint8List bytes, {
    String name = 'package.jingyu-plugin',
    Object? signatureEnvelope,
    bool update = false,
    String? expectedSha256Hex,
    PluginInstallSource source = PluginInstallSource.imported,
  }) async {
    final retained = Uint8List.fromList(bytes);
    final installer = _installer(_MemorySourceReader(retained), source);
    final inspection = await installer.inspect(
      PluginInstallationSource.localPackage(
        Uri.parse('memory://localhost/${Uri.encodeComponent(name)}'),
        expectedSha256Hex: expectedSha256Hex,
      ),
      signatureEnvelope: signatureEnvelope,
    );
    return PluginPreparedInstallation._(
      installer: installer,
      inspection: inspection,
      bytes: retained,
      packageFiles: packageFiles,
      update: update,
    );
  }

  Future<PluginPreparedInstallation> inspectRemote(
    PluginMarketIndexEntry entry, {
    Object? signatureEnvelope,
    bool update = false,
  }) async {
    final cancellation =
        (_remoteEnabled ? _remoteCancellation : null) ??
        (PluginOperationCancellation()..cancel());
    final reader = _CapturingSourceReader(
      _sourceReader ?? IoPluginSourceReader(httpTransport: _transport),
    );
    final installer = _installer(reader, PluginInstallSource.market);
    final inspection = await installer.inspect(
      PluginInstallationSource.remotePackage(
        entry.sourceUri,
        expectedSha256Hex: entry.sha256Hex,
      ),
      signatureEnvelope: signatureEnvelope ?? entry.signatureEnvelope,
      cancellation: cancellation,
    );
    PluginInstallationIssue? issue;
    if (inspection.ok &&
        (inspection.bundle?.id != entry.bundleId ||
            inspection.bundle?.version.toString() != entry.version)) {
      issue = const PluginInstallationIssue(
        PluginInstallationIssueCode.invalidSource,
        'Index identity does not match the inspected package',
      );
    }
    return PluginPreparedInstallation._(
      installer: installer,
      inspection: inspection,
      bytes: reader.bytes ?? Uint8List(0),
      packageFiles: packageFiles,
      update: update,
      cancellation: cancellation,
      issue: issue,
    );
  }

  void configureRemoteIndex(Uri uri, bool enabled) {
    if (!enabled) {
      disableRemoteIndex();
      return;
    }
    if ((uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw const FormatException(
        'Remote index must be a credential-free HTTP(S) URI',
      );
    }
    disableRemoteIndex();
    _remoteUri = uri;
    _remoteEnabled = true;
    _remoteCancellation = PluginOperationCancellation();
    _index = PluginMarketIndex(
      uri: uri,
      transport: _transport,
      remoteEnabled: true,
      platform: platform,
    );
  }

  void disableRemoteIndex() {
    _remoteGeneration++;
    _remoteCancellation?.cancel();
    _remoteCancellation = null;
    _remoteEnabled = false;
    _remoteUri = null;
    _index = null;
  }

  Future<PluginMarketIndexPage> searchRemote({
    String query = '',
    int offset = 0,
    int limit = 50,
    bool refresh = false,
  }) async {
    final index = _index;
    final cancellation = _remoteCancellation;
    final generation = _remoteGeneration;
    if (!_remoteEnabled || index == null || cancellation == null) {
      return const PluginMarketIndexPage(
        ok: false,
        entries: [],
        issue: PluginMarketIndexIssue(
          PluginMarketIndexIssueCode.remoteDisabled,
          '远程市场索引未显式启用',
        ),
      );
    }
    final page = await index.search(
      query: query,
      offset: offset,
      limit: limit,
      installed: manager.installed,
      refresh: refresh,
      cancellation: cancellation,
    );
    if (generation != _remoteGeneration || !_remoteEnabled) {
      return const PluginMarketIndexPage(
        ok: false,
        entries: [],
        issue: PluginMarketIndexIssue(
          PluginMarketIndexIssueCode.cancelled,
          '远程索引已停用，已丢弃旧结果',
        ),
      );
    }
    return page;
  }

  void dispose() => disableRemoteIndex();
}
