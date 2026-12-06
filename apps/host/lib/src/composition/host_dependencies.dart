import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import '../config.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/storage_module.dart';

/// Read-only composition inputs. It is not a mutable service locator or a new
/// global container: fields are only construction adapters over existing objects.
final class HostDependencies {
  const HostDependencies({
    required this.config,
    required this.clock,
    required this.storage,
    required this.urlGuard,
  });

  final HostConfig config;
  final Clock clock;
  final StorageModule storage;
  final UrlGuard urlGuard;

  Database get database => storage.database;
  ColumnCipher get cipher => storage.cipher;
  AuditLog get auditLog => storage.auditLog;
}
