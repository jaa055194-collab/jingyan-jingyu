import 'package:jingyu_core/jingyu_core.dart';

import '../accounts/accounts_module.dart';
import '../accounts/accounts_sql_store.dart';
import '../accounts/db_authenticator.dart';
import '../accounts/password_hasher.dart';
import '../app_update/app_update_module.dart';
import '../app_update/directory_app_release_store.dart';
import '../audit/admin_audit_module.dart';
import '../audit/admin_audit_reader.dart';
import '../client_diagnostics/client_diagnostics_module.dart';
import '../client_diagnostics/client_diagnostics_store.dart';
import '../config.dart';
import '../models/admin_usage_module.dart';
import '../models/admin_usage_reader.dart';
import '../security/url_guard.dart';
import '../storage/migrations.dart';
import '../storage/storage_module.dart';
import '../system/system_module.dart';
import '../voice/voice_access_revocation.dart';
import 'composition_inputs.dart';

typedef PlatformInputs = ({
  HostConfig config,
  Clock clock,
  List<Migration> migrations,
  Future<void> Function(String accountId) onAccountRevoked,
  PasswordHasher? hasher,
});

typedef PlatformComposition = ({
  StoragePorts storage,
  AuthPorts auth,
  UrlGuard urlGuard,
  SystemModule systemModule,
  StorageModule storageModule,
  AccountsModule accountsModule,
  AdminAuditModule adminAuditModule,
  AdminUsageModule adminUsageModule,
  AppUpdateModule appUpdateModule,
  ClientDiagnosticsModule clientDiagnosticsModule,
});

/// Composes only platform capabilities and their real modules. The account
/// revocation callback is lazy and is never invoked during assembly.
PlatformComposition composePlatform(PlatformInputs inputs) {
  final storage = StorageModule(
    databasePath: '${inputs.config.dataDir}/host.sqlite',
    migrations: inputs.migrations,
  );
  final accounts = AccountsDomain(
    store: VoiceAccessRevocationStore(
      SqlAccountsStore(storage.database),
      onAccountRevoked: inputs.onAccountRevoked,
    ),
    clock: inputs.clock,
    hasher: inputs.hasher ?? PasswordHasher(),
  );
  final urlGuard = UrlGuard();
  return (
    storage: StoragePorts(
      database: storage.database,
      cipher: storage.cipher,
      auditLog: storage.auditLog,
      urlGuard: urlGuard,
    ),
    auth: AuthPorts(accounts),
    urlGuard: urlGuard,
    systemModule: SystemModule(
      config: inputs.config,
      clock: inputs.clock,
      audit: storage.auditLog,
      urlGuard: urlGuard,
    ),
    storageModule: storage,
    accountsModule: AccountsModule(domain: accounts),
    adminAuditModule: AdminAuditModule(
      reader: AdminAuditReader(database: storage.database, clock: inputs.clock),
    ),
    adminUsageModule: AdminUsageModule(
      reader: AdminUsageReader(database: storage.database, clock: inputs.clock),
    ),
    appUpdateModule: AppUpdateModule(
      store: DirectoryAppReleaseStore(inputs.config.appReleasesDirectory),
    ),
    clientDiagnosticsModule: ClientDiagnosticsModule(
      clock: inputs.clock,
      store: ClientDiagnosticsStore(
        '${inputs.config.dataDir}/client-diagnostics.sqlite',
      ),
    ),
  );
}
