import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../accounts/db_authenticator.dart';
import '../../audit/audit_log.dart';
import '../../messages/attachments.dart';
import '../../references/content_references.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'group_calendar_routes.dart';
import 'group_collab_routes.dart';
import 'group_media_routes.dart';

/// FR-24 群协作工具（投票/接龙/待办/群相册/群文件/群日历）的宿主模块。
///
/// 六个子域都挂在 `/api/v1/conversations/{conversationId}/...` 下，身份来自
/// 认证 principal（live bearer 复核），成员与历史边界、加密、审计、计数/顺序
/// 权威全部由各服务在宿主事务内判定。本模块只负责装配与路由挂载，不新增跨
/// 模块服务依赖：附件复用既有 [AttachmentService]（构造注入）与宿主 media 目录。
class GroupToolsModule extends HostModule {
  GroupToolsModule({
    required this.database,
    required this.cipher,
    required this.clock,
    required this.accounts,
    required this.audit,
    required this.attachments,
    required this.mediaDir,
    this.references,
  });

  final Database database;
  final ColumnCipher cipher;
  final Clock clock;
  final AccountsDomain accounts;
  final AuditLog audit;
  final AttachmentService attachments;

  /// 附件本体目录（`{dataDir}/media`）；只用于群相册/群文件的有界读取。
  final String mediaDir;

  /// R3/A1 unified reference decision; the default host always wires it.
  final ContentReferenceService? references;

  @override
  String get name => 'group_tools';

  @override
  List<String> get dependsOn => const ['storage', 'social', 'messages'];

  @override
  Future<void> configure(HostServices services) async {
    // 路由层直接使用注入的 database/cipher/clock/accounts/audit；没有需要
    // 提供给其它模块的可变全局状态。
  }

  @override
  void mount(Router router) {
    mountGroupCollabRoutes(
      router,
      database: database,
      cipher: cipher,
      clock: clock,
      accounts: accounts,
      audit: audit,
    );
    mountGroupCalendarRoutes(
      router,
      database: database,
      cipher: cipher,
      clock: clock,
      accounts: accounts,
      audit: audit,
    );
    mountGroupMediaRoutes(
      router,
      database: database,
      cipher: cipher,
      clock: clock,
      accounts: accounts,
      audit: audit,
      attachments: attachments,
      mediaDir: mediaDir,
      references: references,
    );
  }
}