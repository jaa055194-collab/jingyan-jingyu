import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import '../accounts/db_authenticator.dart';
import '../audit/audit_log.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';

/// The storage capabilities shared by composers, without exposing the storage
/// module lifecycle or a mutable service locator.
final class StoragePorts {
  const StoragePorts({
    required this.database,
    required this.cipher,
    required this.auditLog,
    required this.urlGuard,
  });

  final Database database;
  final ColumnCipher cipher;
  final AuditLog auditLog;

  /// 出站 URL/DNS 防护：媒体能力（vision/tts/asr/embedding）装配时按请求重查。
  final UrlGuard urlGuard;
}

/// Authentication is derived from the one real account domain on every use,
/// matching the previous default assembly.
final class AuthPorts {
  const AuthPorts(this.accounts);

  final AccountsDomain accounts;

  Authenticator get authenticate => DbAuthenticator(accounts).call;
}
